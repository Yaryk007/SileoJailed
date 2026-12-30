#import "Contrib/UIColor+HTMLColors.h"
#import "UI/WhiteBlur/WhiteBlur.h"
#import "Backend/Control File Parser/ControlFileParserFast.h"

#include <spawn.h>
#import "Backend/C Contrib/dpkgversion.h"
#import "Backend/C Contrib/decompression.h"

// L1ght jailed backend (Terminus/DarkSword KRW + TaskRop RemoteCall).
#import "../Vendor/Lara/kexploit/darksword.h"
#import "../Vendor/Lara/kexploit/offsets.h"
#import "../Vendor/Lara/kexploit/utils.h"
#import "../Vendor/Lara/kexploit/pe/vnode.h"
#import "../Vendor/Lara/kexploit/pe/sbx.h"
#import "../Vendor/Lara/kexploit/pe/apfs.h"
#import "../App/L1ghtTerminusBridge.h"
#import "../App/DebDecompress.h"
#import "../App/JailedTweakEngine.h"
#import "../RemoteCall/L1ghtRemoteCall.h"
#import "../RemoteCall/L1ghtLiveTweaks.h"

#if TARGET_OS_MACCATALYST
#import "LaunchAsRoot.h"
#endif

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
int posix_spawnattr_set_persona_np(const posix_spawnattr_t* __restrict, uid_t, uint32_t);
int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t* __restrict, uid_t);
int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t* __restrict, uid_t);

@interface UITabBar (Private)
@property (assign, setter=_setBlurEnabled:, nonatomic) BOOL _blurEnabled;
@end

@interface UIApplication (Private)
-(void)_setForcedUserInterfaceLayoutDirection:(long long)arg1 ;
@end

@interface UITabBarItem (Private)
- (UIView *)view;
-(void)_setInternalTitle:(id)arg1 ;
@end

@interface UINavigationBar (Private)
@property (assign, setter=_setBackgroundOpacity:, nonatomic) CGFloat _backgroundOpacity API_AVAILABLE(ios(11.0));
@end

@interface UIImage (Private)
+ (UIImage *)kitImageNamed:(NSString *)imageName;
@end

@interface UIPickerView (Private)
@property (setter=_setTextColor:,getter=_textColor,nonatomic,retain) UIColor* textColor;
@end

@interface UITableView (Private)
-(BOOL)allowsFooterViewsToFloat;
@end
