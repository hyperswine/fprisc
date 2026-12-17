// Synchronous MPS. The VM owns the inputs and output for this call only.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <string.h>

static MPSMatrix *matrix(id<MTLDevice> device, const float *data, size_t rows, size_t cols) {
    size_t bytes = rows * cols * sizeof(float);
    MPSMatrixDescriptor *desc = [MPSMatrixDescriptor matrixDescriptorWithRows:rows
        columns:cols rowBytes:cols * sizeof(float) dataType:MPSDataTypeFloat32];
    id<MTLBuffer> buffer = data ?
        [device newBufferWithBytes:data length:bytes options:MTLResourceStorageModeShared] :
        [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!buffer) return nil;
    MPSMatrix *result = [[[MPSMatrix alloc] initWithBuffer:buffer descriptor:desc] autorelease];
    [buffer release];
    return result;
}

int sol_ml_mps(int m, int k, int n, const float *a, const float *b, float *out) {
    @autoreleasepool {
        static id<MTLDevice> device;
        static id<MTLCommandQueue> queue;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            device = MTLCreateSystemDefaultDevice();
            if (device && MPSSupportsMTLDevice(device)) queue = [device newCommandQueue];
        });
        if (!queue) return 0;
        @try {
            MPSMatrix *left = matrix(device,a,m,k), *right = matrix(device,b,k,n);
            MPSMatrix *result = matrix(device,NULL,m,n);
            id<MTLCommandBuffer> command = [queue commandBuffer];
            if (!left || !right || !result || !command) return 0;
            MPSMatrixMultiplication *op = [[[MPSMatrixMultiplication alloc]
                initWithDevice:device transposeLeft:NO transposeRight:NO resultRows:m
                resultColumns:n interiorColumns:k alpha:1.0 beta:0.0] autorelease];
            if (!op) return 0;
            [op encodeToCommandBuffer:command leftMatrix:left rightMatrix:right resultMatrix:result];
            [command commit];
            [command waitUntilCompleted];
            if (command.status != MTLCommandBufferStatusCompleted) return 0;
            memcpy(out,result.data.contents,(size_t)m*n*sizeof(float));
            return 1;
        } @catch (NSException *exception) {
            if (getenv("SOL_METAL_TRACE")) NSLog(@"Sol MPS: %@", exception.reason);
            return 0;
        }
    }
}
