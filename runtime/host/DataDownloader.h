#pragma once
#import <Foundation/Foundation.h>

typedef void (^AoeDownloadProgressBlock)(int64_t doneBytes,
                                         int64_t totalBytes,
                                         NSInteger doneShards,
                                         NSInteger totalShards,
                                         double bytesPerSec,
                                         NSString *detail);

typedef void (^AoeDownloadCompletionBlock)(NSError * _Nullable error);

@interface AoeDataDownloader : NSObject
+ (NSString *)defaultManifestURL;
- (void)startWithManifestURL:(NSString *)manifestURL
                     destDir:(NSString *)destDir
                    progress:(AoeDownloadProgressBlock)progress
                  completion:(AoeDownloadCompletionBlock)completion;
- (void)cancel;
@end
