// "Shadow color" pane: red / green / blue sliders + a hex field + a live preview swatch.
// Values are stored as ShadowColorR / ShadowColorG / ShadowColorB (0-255) in com.jjlulz.liquidass12.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@class PSSpecifier;

@interface PSTableCell : UITableViewCell
- (id)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuse specifier:(PSSpecifier *)specifier;
- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier;
@end

@interface PSListController : UIViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
- (void)reloadSpecifierID:(NSString *)identifier animated:(BOOL)animated;
- (void)reloadSpecifiers;
@end

static CFStringRef const kDomain = CFSTR("com.jjlulz.liquidass12");

static CGFloat LGStoredChannel(CFStringRef key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, kDomain);
    CGFloat result = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        double number = 0;
        CFNumberGetValue(value, kCFNumberDoubleType, &number);
        result = (CGFloat)number;
    }
    if (value) CFRelease(value);
    return fmin(255.0, fmax(0.0, result));
}

static UIColor *LGStoredShadowColor(void) {
    return [UIColor colorWithRed:LGStoredChannel(CFSTR("ShadowColorR")) / 255.0
                           green:LGStoredChannel(CFSTR("ShadowColorG")) / 255.0
                            blue:LGStoredChannel(CFSTR("ShadowColorB")) / 255.0 alpha:1.0];
}

#pragma mark - preview cell

@interface LGColorPreviewCell : PSTableCell
@end

@implementation LGColorPreviewCell {
    UIView *_swatch;
}

- (id)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuse specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:style reuseIdentifier:reuse specifier:specifier];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _swatch = [[UIView alloc] initWithFrame:CGRectZero];
    _swatch.layer.cornerRadius = 14.0;
    _swatch.layer.borderWidth = 1.0;
    _swatch.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.35].CGColor;
    [self.contentView addSubview:_swatch];
    _swatch.backgroundColor = LGStoredShadowColor();
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    _swatch.backgroundColor = LGStoredShadowColor();
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _swatch.frame = CGRectInset(self.contentView.bounds, 16.0, 8.0);
    _swatch.backgroundColor = LGStoredShadowColor();
}

@end

#pragma mark - controller

@interface LGShadowColorController : PSListController
@end

@implementation LGShadowColorController

// the real storage of PSListController is filled through its own setter (see LGRootListController)
- (NSArray *)specifiers {
    Ivar ivar = class_getInstanceVariable([PSListController class], "_specifiers");
    NSArray *current = ivar ? object_getIvar(self, ivar) : nil;
    if (![current isKindOfClass:NSArray.class] || current.count == 0) {
        current = [self loadSpecifiersFromPlistName:@"ShadowColor" target:self];
        [self setValue:current forKey:@"specifiers"];
    }
    return current;
}

// sliders save through the stock path; just refresh the swatch row afterwards
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    [self reloadSpecifierID:@"preview" animated:NO];
}

- (id)hexValue:(PSSpecifier *)specifier {
    return [NSString stringWithFormat:@"%02X%02X%02X",
            (unsigned)lround(LGStoredChannel(CFSTR("ShadowColorR"))),
            (unsigned)lround(LGStoredChannel(CFSTR("ShadowColorG"))),
            (unsigned)lround(LGStoredChannel(CFSTR("ShadowColorB")))];
}

- (void)setHexValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *text = [[value description] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([text hasPrefix:@"#"]) text = [text substringFromIndex:1];
    if (text.length == 3) {   // "F80" -> "FF8800"
        unichar c[3];
        [text getCharacters:c range:NSMakeRange(0, 3)];
        text = [NSString stringWithFormat:@"%C%C%C%C%C%C", c[0], c[0], c[1], c[1], c[2], c[2]];
    }
    unsigned int rgb = 0;
    NSScanner *scanner = [NSScanner scannerWithString:text];
    if (text.length != 6 || ![scanner scanHexInt:&rgb] || !scanner.isAtEnd) {
        [self reloadSpecifiers];   // invalid: show the stored value again
        return;
    }
    CFPreferencesSetAppValue(CFSTR("ShadowColorR"), (__bridge CFNumberRef)@((rgb >> 16) & 0xFF), kDomain);
    CFPreferencesSetAppValue(CFSTR("ShadowColorG"), (__bridge CFNumberRef)@((rgb >> 8) & 0xFF), kDomain);
    CFPreferencesSetAppValue(CFSTR("ShadowColorB"), (__bridge CFNumberRef)@(rgb & 0xFF), kDomain);
    CFPreferencesAppSynchronize(kDomain);
    [self reloadSpecifiers];       // sliders + swatch pick up the new values
}

@end
