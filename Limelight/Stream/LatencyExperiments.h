#pragma once
#import <Foundation/Foundation.h>

typedef NS_OPTIONS(NSUInteger, MLLatencyExperiments) {
    MLLatencyExperimentGamepadQueue = 1 << 0,
    MLLatencyExperimentMetal = 1 << 1,
    MLLatencyExperimentSampleCache = 1 << 2,
    MLLatencyExperimentDecodeCatchUp = 1 << 3,
};
