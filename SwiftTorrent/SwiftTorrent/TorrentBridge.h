#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TorrentBridge : NSObject
- (instancetype)initWithLocalOnly:(BOOL)localOnly;
+ (BOOL)shouldStopComplete:(BOOL)complete uploaded:(int64_t)uploaded downloaded:(int64_t)downloaded;
- (nullable NSString *)inspect:(NSData *)metadata error:(NSError **)error;
- (nullable NSString *)add:(NSData *)metadata destination:(NSString *)destination resumePath:(NSString *)resumePath paused:(BOOL)paused uploaded:(int64_t)uploaded downloaded:(int64_t)downloaded error:(NSError **)error;
- (NSData *)snapshots;
- (void)setPaused:(BOOL)paused identifier:(NSString *)identifier;
- (BOOL)canDeleteFilesForIdentifier:(NSString *)identifier NS_SWIFT_NAME(canDeleteFiles(for:));
- (void)remove:(NSString *)identifier deleteFiles:(BOOL)deleteFiles;
- (nullable NSString *)takeDeletionFailures;
- (void)checkpoint;
- (nullable NSString *)takeCheckpointFailures;
- (nullable NSString *)checkpointForShutdown;
- (void)close;
@end

NS_ASSUME_NONNULL_END
