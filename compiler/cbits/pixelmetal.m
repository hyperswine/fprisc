#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> pipeline;

static void prepare(void) {
    device = MTLCreateSystemDefaultDevice();
    queue = [device newCommandQueue];
    NSString *shader = @"#include <metal_stdlib>\nusing namespace metal;\n"
      "kernel void tint(device uint *p [[buffer(0)]], constant uint4 &params [[buffer(1)]],"
      "uint i [[thread_position_in_grid]]) { if(i>=params.z)return; uint x=p[i], y=x & 0xff000000u;"
      "for(uint s=0;s<24;s+=8){uint a=(x>>s)&255u,b=(params.x>>s)&255u;"
      "y|=((a*(255u-params.y)+b*params.y+127u)/255u)<<s;}p[i]=y;}";
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:shader options:nil error:&error];
    id<MTLFunction> fn = [library newFunctionWithName:@"tint"];
    if (fn) pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
    [fn release];
    [library release];
}

int sol_metal_tint(int64_t *pixels, size_t count, uint32_t tint, uint32_t weight) {
    @autoreleasepool {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ prepare(); });
        if (!queue || !pipeline || count > UINT32_MAX || count > device.maxBufferLength / 4) return 0;
        id<MTLBuffer> buffer = [device newBufferWithLength:count * 4 options:MTLResourceStorageModeShared];
        if (!buffer) return 0;
        uint32_t *packed = buffer.contents;
        for (size_t i = 0; i < count; ++i) packed[i] = (uint32_t)pixels[i];
        id<MTLCommandBuffer> command = [queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) { [buffer release]; return 0; }
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:buffer offset:0 atIndex:0];
        uint32_t params[4] = {tint, weight, (uint32_t)count, 0};
        [encoder setBytes:params length:sizeof params atIndex:1];
        NSUInteger width = MIN(count, pipeline.threadExecutionWidth);
        [encoder dispatchThreadgroups:MTLSizeMake((count + width - 1) / width, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(width, 1, 1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        BOOL ok = command.status == MTLCommandBufferStatusCompleted;
        if (ok) for (size_t i = 0; i < count; ++i) pixels[i] = packed[i];
        [buffer release];
        return ok;
    }
}
