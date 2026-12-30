#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs a converted `.js` tweak inside JavaScriptCore. RemoteCall APIs exposed
/// to the script execute against SpringBoard through L1ghtRemoteCallRunInSession
/// (Terminus KRW / DarkSword), and timers created by the script re-enter that
/// session for every tick. `completion` is always called on the main queue.
FOUNDATION_EXPORT void JailedTweakEngineRun(NSString *tweakID,
                                            NSString *tweakName,
                                            NSString *script,
                                            void (^ _Nullable completion)(BOOL ok, NSString *message));

/// Synchronous variant intended for background queues (package queue/import).
/// Returns after the initial script evaluation completes. Active timers keep
/// running until JailedTweakEngineStop / JailedTweakEngineStopAll.
FOUNDATION_EXPORT BOOL JailedTweakEngineRunSync(NSString *tweakID,
                                                NSString *tweakName,
                                                NSString *script,
                                                NSString * _Nullable * _Nullable message);

FOUNDATION_EXPORT void JailedTweakEngineStop(NSString *tweakID);
FOUNDATION_EXPORT void JailedTweakEngineStopAll(void);
FOUNDATION_EXPORT BOOL JailedTweakEngineHasActiveRun(NSString *tweakID);

NS_ASSUME_NONNULL_END
