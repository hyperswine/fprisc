// Sol's synchronous, exact integer map backend. VM memory is borrowed for
// the duration of the call only. No device pointer escapes to a transaction.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <time.h>
#include <string.h>

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static NSCache *pipelines;
static id<MTLBuffer> scratch, fault;
static dispatch_queue_t compilerQueue;
static NSMutableSet *pending;

static void initMaps(void) {
    device = MTLCreateSystemDefaultDevice();
    queue = [device newCommandQueue];
    fault = [device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
}

// Cache by complete generated source. Constants captured at call sites are
// supplied as arguments and do not specialize the pipeline.
static void compileMap(NSString *source) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ initMaps(); });
    id<MTLComputePipelineState> ps = nil;
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
    id<MTLFunction> fn = [lib newFunctionWithName:@"solMap"];
    if (fn) ps = [device newComputePipelineStateWithFunction:fn error:&error];
    [fn release];
    [lib release];
    if (!ps && getenv("SOL_METAL_TRACE")) NSLog(@"Sol Metal pipeline: %@", error);
    @synchronized(pipelines) {
        [pipelines setObject:ps ? (id)ps : [NSNull null] forKey:source];
        [pending removeObject:source];
    }
    [ps release];
}

// 1 warm, 2 compiled, 0 unavailable, -1 numeric guard failed, -2 preparing.
// elapsed includes allocation, both copies and the wait, excluding compilation.
int sol_metal_map(const char *src, const int64_t *in, int64_t *out, size_t n,
                  const int64_t *args, size_t argc, int automatic, uint64_t *elapsed) {
    @autoreleasepool {
        static dispatch_once_t once;
        if (!n || n > UINT32_MAX || argc > 32) return 0;
        dispatch_once(&once, ^{
            pipelines = [[NSCache alloc] init];
            pipelines.countLimit = 64;
            pending = [[NSMutableSet alloc] init];
            compilerQueue = dispatch_queue_create("sol.metal.compile", DISPATCH_QUEUE_SERIAL);
        });
        NSString *source = [NSString stringWithUTF8String:src];
        id entry;
        @synchronized(pipelines) {
            entry = [[[pipelines objectForKey:source] retain] autorelease];
            if (!entry && automatic) {
                // Only the copied NSString crosses threads, never VM pointers.
                if (![pending containsObject:source] && pending.count < 8) {
                    [pending addObject:source];
                    dispatch_async(compilerQueue, ^{ @autoreleasepool { compileMap(source); } });
                }
                return -2;
            }
        }
        BOOL hit = entry != nil;
        if (!hit) {
            dispatch_sync(compilerQueue, ^{ compileMap(source); });
            entry = [[[pipelines objectForKey:source] retain] autorelease];
        }
        if (!entry || entry == [NSNull null] || !queue || !fault ||
            n > device.maxBufferLength / sizeof(int64_t)) return 0;
        id<MTLComputePipelineState> ps = entry;
        // One in-flight call owns both shared buffers until completion.
        @synchronized(queue) {
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            size_t bytes = n * sizeof(int64_t);
            if (scratch.length < bytes) {
                [scratch release];
                scratch = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
            }
            if (!scratch) return 0;
            memcpy(scratch.contents, in, bytes);
            *(uint32_t *)fault.contents = 0;
            id<MTLCommandBuffer> cmd = [queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
            if (!enc) return 0;
            [enc setComputePipelineState:ps];
            [enc setBuffer:scratch offset:0 atIndex:0];
            [enc setBuffer:fault offset:0 atIndex:1];
            [enc setBytes:args length:MAX(argc, 1) * sizeof(int64_t) atIndex:2];
            [enc dispatchThreads:MTLSizeMake(n, 1, 1)
                 threadsPerThreadgroup:MTLSizeMake(MIN(256, ps.maxTotalThreadsPerThreadgroup), 1, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.status != MTLCommandBufferStatusCompleted) return 0;
            if (*(uint32_t *)fault.contents) return -1;
            memcpy(out, scratch.contents, bytes);
            *elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            return hit ? 1 : 2;
        }
    }
}
