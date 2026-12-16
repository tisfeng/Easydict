//
//  EZTitlebar.m
//  Easydict
//
//  Created by tisfeng on 2022/11/19.
//  Copyright © 2022 izual. All rights reserved.
//

#import "EZTitlebar.h"
#import "EZTitleBarMoveView.h"
#import "NSObject+EZWindowType.h"
#import "NSImage+EZResize.h"
#import "NSImage+EZSymbolmage.h"
#import "NSObject+EZDarkMode.h"
#import "EZBaseQueryWindow.h"


typedef NS_ENUM(NSInteger, EZTitlebarButtonType) {
    EZTitlebarButtonTypePin = 0,
    EZTitlebarButtonTypeGoogle,
    EZTitlebarButtonTypeAppleDic,
    EZTitlebarButtonTypeEudicDic,
};

@interface EZTitlebar ()

@property (nonatomic, strong) NSStackView *stackView;
@property (nonatomic, strong) NSStackView *historyStackView;
@property (nonatomic, strong) NSButton *previousQueryButton;
@property (nonatomic, strong) NSButton *nextQueryButton;
@property (nonatomic, strong) NSMenu *quickActionMenu;
@property (nonatomic, strong) NSMenuItem *addToFavoritesMenuItem;

@property (nonatomic, assign) CGSize buttonSize;
@property (nonatomic, assign) CGFloat buttonWidth;
@property (nonatomic, assign) CGFloat buttonPadding;

@property (nonatomic, assign) CGSize imageSize;
@property (nonatomic, assign) CGFloat imageWidth;

@end

@implementation EZTitlebar

- (instancetype)initWithFrame:(NSRect)frameRect {
    if (self = [super initWithFrame:frameRect]) {
        [self setup];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setup {
    self.buttonWidth = 24;
    self.imageWidth = 20;
    self.buttonPadding = 4;
    
    self.buttonSize = CGSizeMake(self.buttonWidth, self.buttonWidth);
    self.imageSize = CGSizeMake(self.imageWidth, self.imageWidth);
    
    [self addSubview:self.pinButton];
    [self addSubview:self.stackView];
    self.previousQueryButton = [NSButton buttonWithTitle:@"" target:self action:@selector(showPreviousQuery:)];
    self.nextQueryButton = [NSButton buttonWithTitle:@"" target:self action:@selector(showNextQuery:)];
    for (NSButton *button in @[self.previousQueryButton, self.nextQueryButton]) {
        button.controlSize = NSControlSizeSmall;
        button.font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeSmall]];
        button.refusesFirstResponder = YES;
    }
    self.historyStackView = [NSStackView stackViewWithViews:@[self.previousQueryButton, self.nextQueryButton]];
    self.historyStackView.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    self.historyStackView.alignment = NSLayoutAttributeCenterY;
    self.historyStackView.spacing = self.buttonPadding;
    [self addSubview:self.historyStackView];
    [self updateHistoryButtonTitles];
    [self updateHistoryNavigationButtons];

    NSNotificationCenter *defaultCenter = [NSNotificationCenter defaultCenter];
    [defaultCenter addObserver:self selector:@selector(updateTitlebar) name:NSNotification.linkButtonUpdated object:nil];
    [defaultCenter addObserver:self selector:@selector(updateTitlebar) name:NSNotification.languagePreferenceChanged object:nil];
}

- (void)updateTitlebar {
    /**
     Fix appcenter issue, seems cannot remove self.subviews 🤔
     
     -[EZTitlebar updateConstraints]
     EZTitlebar.m, line 64
     SIGABRT: *** Collection <__NSArrayM: 0x6000036e45d0> was mutated while being enumerated.
     */
    
    // Remove and dealloc all views to refresh UI.
    
    [_pinButton removeFromSuperview];
    [_stackView removeFromSuperview];
    _stackView = nil;
    _quickActionButton = nil;
    _quickActionMenu = nil;

    [self updatePinButton];
    
    [self addSubview:self.pinButton];
    [self addSubview:self.stackView];
    [self updateHistoryButtonTitles];
    
    [self setNeedsUpdateConstraints:YES];
}

- (void)updateConstraints {
    CGFloat margin = EZHorizontalCellSpacing_10;
    CGFloat topOffset = EZTitlebarHeight_28 - self.buttonWidth;
    
    [self.pinButton mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.width.height.mas_equalTo(self.buttonWidth);
        make.left.inset(margin);
        make.top.equalTo(self).offset(topOffset);
    }];
    
    [self.stackView mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.top.equalTo(self).offset(topOffset);
        make.right.equalTo(self).offset(-margin);
    }];

    [self.historyStackView mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.centerY.equalTo(self.pinButton);
        make.right.equalTo(self.stackView.mas_left).offset(-2 * self.buttonPadding);
    }];
    
    if (MyConfiguration.shared.showQuickActionButton) {
        [self.stackView addArrangedSubview:self.quickActionButton];
    }
    
    for (NSNumber *typeNumber in [self shortcutButtonTypes]) {
        EZTitlebarButtonType buttonType = typeNumber.integerValue;
        EZOpenLinkButton *button = [self buttonWithType:buttonType];
        [self.stackView addArrangedSubview:button];
    }
    [self updateShortcutButtonsToolTip];
    
    [super updateConstraints];
}

#pragma mark - Public Methods

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self updateHistoryNavigationButtons];
}

- (void)updateHistoryNavigationButtons {
    EZBaseQueryWindow *window = (EZBaseQueryWindow *)self.window;
    self.historyStackView.hidden = !MyConfiguration.shared.enableQueryRecords;
    self.previousQueryButton.enabled = window.queryViewController.canNavigateToPreviousQuery;
    self.nextQueryButton.enabled = window.queryViewController.canNavigateToNextQuery;
}

- (void)updateHistoryButtonTitles {
    self.previousQueryButton.title = NSLocalizedString(@"history.previous", nil);
    self.nextQueryButton.title = NSLocalizedString(@"history.next", nil);
    self.previousQueryButton.toolTip = [self.previousQueryButton.title stringByAppendingString:@" (⌃⌘←)"];
    self.nextQueryButton.toolTip = [self.nextQueryButton.title stringByAppendingString:@" (⌃⌘→)"];
}

- (void)updateShortcutButtonsToolTip {
    for (NSNumber *typeNumber in [self shortcutButtonTypes]) {
        EZTitlebarButtonType buttonType = typeNumber.integerValue;
        EZOpenLinkButton *button = [self buttonWithType:buttonType];
        button.toolTip = [self toolTipStrWithButtonType:buttonType];
    }
}


#pragma mark - Actions

- (void)showPreviousQuery:(NSButton *)sender {
    EZBaseQueryWindow *window = (EZBaseQueryWindow *)self.window;
    [window.queryViewController showPreviousQuery];
}

- (void)showNextQuery:(NSButton *)sender {
    EZBaseQueryWindow *window = (EZBaseQueryWindow *)self.window;
    [window.queryViewController showNextQuery];
}

- (void)replaceNewlineWithSpace {
    _menuActionBlock(EZTitlebarQuickActionReplaceNewlineWithSpace);
}

- (void)removeCodeCommentSymbols {
    _menuActionBlock(EZTitlebarQuickActionRemoveCommentBlockSymbols);
}

- (void)splitWords {
    _menuActionBlock(EZTitlebarQuickActionWordsSegmentation);
}

- (void)goToSettings {
    [[NSNotificationCenter defaultCenter] postNotificationName:EZOpenSettingsNotification object:nil];
}

#pragma mark - Getter && Setter

- (EZOpenLinkButton *)pinButton {
    if (!_pinButton) {
        EZOpenLinkButton *pinButton = [[EZOpenLinkButton alloc] init];
        _pinButton = pinButton;
        
        pinButton.contentTintColor = [NSColor clearColor];
        pinButton.clickBlock = nil;
        self.pin = NO;
        
        mm_weakify(self);
        [pinButton setMouseDownBlock:^(EZButton *_Nonnull button) {
//            MMLogInfo(@"pin mouse down, state: %ld", button.buttonState);
            mm_strongify(self);
            self.pin = !self.pin;
        }];
        
        [pinButton setMouseUpBlock:^(EZButton *_Nonnull button) {
//            MMLogInfo(@"pin mouse up, state: %ld", button.buttonState);
            mm_strongify(self);
            BOOL oldPin = !self.pin;
            
            // This means clicked pin button.
            if (button.state == EZButtonHoverState) {
                self.pin = !oldPin;
            } else if (button.buttonState == EZButtonNormalState) {
                self.pin = oldPin;
            }
        }];

        [self executeOnAppearanceChange:^(EZTitlebar *titlebar, BOOL isDarkMode) {
            [titlebar updatePinButtonImage];
        }];
    }
    return _pinButton;
}

- (NSStackView *)stackView {
    if (!_stackView) {
        _stackView = [[NSStackView alloc] init];
        _stackView.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        _stackView.spacing = self.buttonPadding;
        _stackView.alignment = NSLayoutAttributeCenterY;
        _stackView.userInterfaceLayoutDirection = NSUserInterfaceLayoutDirectionRightToLeft;
    }
    return _stackView;
}

- (NSMenu *)quickActionMenu {
    if (!_quickActionMenu) {
        NSMenu *menu = [NSMenu new];
        NSArray *menuSections = @[
            @[
                @{
                    @"title" : @"add_to_favorites",
                    @"action" : NSStringFromSelector(@selector(addFavoriteIfNeeded))
                },
                @{
                    @"title" : @"replace_newline_with_space",
                    @"action" : NSStringFromSelector(@selector(replaceNewlineWithSpace))
                },
                @{
                    @"title" : @"remove_code_comment_symbols",
                    @"action" : NSStringFromSelector(@selector(removeCodeCommentSymbols))
                },
                @{
                    @"title" : @"split_words",
                    @"action" : NSStringFromSelector(@selector(splitWords))
                }
            ],
            @[
                @{
                    @"title" : @"open_app_settings",
                    @"action" : NSStringFromSelector(@selector(goToSettings))
                }
            ]
        ];
        
        for (NSArray *section in menuSections) {
            for (NSDictionary *itemDict in section) {
                NSString *titleKey = itemDict[@"title"];
                NSString *title = NSLocalizedString(titleKey, nil);
                SEL action = NSSelectorFromString(itemDict[@"action"]);
                NSMenuItem *menuItem = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
                menuItem.target = self;
                if (action == @selector(addFavoriteIfNeeded)) {
                    self.addToFavoritesMenuItem = menuItem;
                }
                [menu addItem:menuItem];
            }
            // Add separatorItem
            if (section != menuSections.lastObject && section.count > 0) {
                [menu addItem:[NSMenuItem separatorItem]];
            }
        }
        _quickActionMenu = menu;
    }
    return _quickActionMenu;
}

- (EZOpenLinkButton *)quickActionButton {
    if (!_quickActionButton) {
        EZOpenLinkButton *quickActionButton = [[EZOpenLinkButton alloc] init];
        _quickActionButton = quickActionButton;
        NSImage *image = [NSImage ez_imageWithSymbolName:@"switch.2"];
        quickActionButton.image = image;
        quickActionButton.toolTip = NSLocalizedString(@"quick_action", nil);
        
        mm_weakify(self);
        [quickActionButton setClickBlock:^(EZButton *_Nonnull button) {
            mm_strongify(self);
            NSMenu *menu = self.quickActionMenu;
            self.addToFavoritesMenuItem.hidden = !MyConfiguration.shared.enableQueryRecords;
            [menu popUpBelowView:self.quickActionButton];
        }];
        
        NSColor *lightTintColor = [NSColor mm_colorWithHexString:@"#797A7F"];
        NSColor *darkTintColor = [NSColor mm_colorWithHexString:@"#C0C1C4"];
        CGSize imageSize = CGSizeMake(20, 20);
        
        [quickActionButton executeOnAppearanceChange:^(EZButton *button, BOOL isDarkMode) {
            NSColor *tintColor = isDarkMode ? darkTintColor : lightTintColor;
            button.image = [[image imageWithTintColor:tintColor] resizeToSize:imageSize];
        }];
        
        [quickActionButton mas_makeConstraints:^(MASConstraintMaker *make) {
            make.size.mas_equalTo(24);
        }];
    }
    return _quickActionButton;
}

- (EZOpenLinkButton *)googleButton {
    if (!_googleButton) {
        _googleButton = [self createButtonWithLink:EZGoogleWebSearchURL 
                                         imageName:@"google_icon"
                                        buttonType:EZTitlebarButtonTypeGoogle];
    }
    return _googleButton;
}

- (EZOpenLinkButton *)appleDictionaryButton {
    if (!_appleDictionaryButton) {
        _appleDictionaryButton = [self createButtonWithLink:EZAppleDictionaryAppURLScheme 
                                                  imageName:EZServiceTypeAppleDictionary
                                                 buttonType:EZTitlebarButtonTypeAppleDic];
    }
    return _appleDictionaryButton;
}

- (EZOpenLinkButton *)eudicButton {
    if (!_eudicButton) {
        _eudicButton = [self createButtonWithLink:EZEudicAppURLScheme 
                                        imageName:@"Eudic"
                                       buttonType:EZTitlebarButtonTypeEudicDic];
    }
    return _eudicButton;
}


- (BOOL)pin {
    EZBaseQueryWindow *window = (EZBaseQueryWindow *)self.window;
    return window.pin;
}

- (void)setPin:(BOOL)pin {
    [(EZBaseQueryWindow *)self.window updateWindowLevel:pin];

    [self updatePinButton];
}

- (NSArray<NSNumber *> *)shortcutButtonTypes {
    NSMutableArray *shortcutButtonTypes = [NSMutableArray array];
    
    // Google
    if (MyConfiguration.shared.showGoogleQuickLink) {
        [shortcutButtonTypes addObject:@(EZTitlebarButtonTypeGoogle)];
    }
    
    // Apple Dictionary
    if (MyConfiguration.shared.showAppleDictionaryQuickLink) {
        [shortcutButtonTypes addObject:@(EZTitlebarButtonTypeAppleDic)];
    }
    
    // Eudic
    if (MyConfiguration.shared.showEudicQuickLink) {
        // Fix https://github.com/tisfeng/Easydict/issues/957#issuecomment-3261505123
        // Since edudic has multiple bundle ids, we don't check if installed.
        [shortcutButtonTypes addObject:@(EZTitlebarButtonTypeEudicDic)];
    }
    
    return shortcutButtonTypes.copy;
}

#pragma mark -

- (EZOpenLinkButton *)createButtonWithLink:(NSString *)link
                                 imageName:(NSString *)imageName
                                buttonType:(EZTitlebarButtonType)buttonType
{
    EZOpenLinkButton *button = [[EZOpenLinkButton alloc] init];
    button.link = link;
    button.image = [[NSImage imageNamed:imageName] resizeToSize:self.imageSize];
    button.toolTip = [self toolTipStrWithButtonType:buttonType];
    button.contentTintColor = NSColor.clearColor;
    
    [button mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.size.mas_equalTo(self.buttonSize);
    }];
    
    return button;
}

- (EZOpenLinkButton *)buttonWithType:(EZTitlebarButtonType)buttonType {
    EZOpenLinkButton *button;
    switch (buttonType) {
        case EZTitlebarButtonTypeGoogle: {
            button = self.googleButton;
            break;
        }
        case EZTitlebarButtonTypeAppleDic: {
            button = self.appleDictionaryButton;
            break;
        }
        case EZTitlebarButtonTypeEudicDic: {
            button = self.eudicButton;
            break;
        }
        default:
            break;
    }
    
    return button;
}


- (NSString *)toolTipStrWithButtonType:(EZTitlebarButtonType)type {
    NSString *toolTipStr = @"";
    NSString *shortcutStr = @"";
    NSString *hint = @"";
    if (type == EZTitlebarButtonTypePin) {
        shortcutStr = MyConfiguration.shared.pinShortcutString;
        hint = self.pin ? NSLocalizedString(@"unpin", nil) : NSLocalizedString(@"pin", nil);
    } else if (type == EZTitlebarButtonTypeGoogle) {
        shortcutStr = MyConfiguration.shared.googleShortcutString;
        hint = NSLocalizedString(@"open_in_google", nil);
    } else if (type == EZTitlebarButtonTypeAppleDic) {
        shortcutStr = MyConfiguration.shared.appleDictShortcutString;
        hint = NSLocalizedString(@"open_in_apple_dictionary", nil);
    } else if (type == EZTitlebarButtonTypeEudicDic) {
        shortcutStr = MyConfiguration.shared.eudicDictShortcutString;
        hint = NSLocalizedString(@"open_in_eudic", nil);
    }
    if (shortcutStr.length != 0) {
        toolTipStr = [NSString stringWithFormat:@"%@, %@", hint, shortcutStr];
    } else {
        toolTipStr = [NSString stringWithFormat:@"%@", hint];
    }
    return toolTipStr;
}

- (void)updatePinButton {
    self.pinButton.toolTip = [self toolTipStrWithButtonType:EZTitlebarButtonTypePin];
    [self updatePinButtonImage];
}

- (void)updatePinButtonImage {
    CGFloat imageWidth = 18;
    CGSize imageSize = CGSizeMake(imageWidth, imageWidth);

    // Since the system's dark picture mode cannot dynamically follow the mode switch changes, we manually implement dark mode picture coloring.
    NSColor *pinNormalLightTintColor = [NSColor mm_colorWithHexString:@"#797A7F"];
    NSColor *pinNormalDarkTintColor = [NSColor mm_colorWithHexString:@"#C0C1C4"];

    NSImage *normalImage = [[NSImage imageNamed:@"new_pin_normal"] resizeToSize:imageSize];
    NSImage *selectedImage = [[NSImage imageNamed:@"new_pin_selected"] resizeToSize:imageSize];

    BOOL isDarkMode = self.pinButton.isDarkMode;
    NSColor *pinTintColor = isDarkMode ? pinNormalDarkTintColor : pinNormalLightTintColor;
    NSImage *normalTintedImage = [normalImage imageWithTintColor:pinTintColor];
    self.pinButton.image = self.pin ? selectedImage : normalTintedImage;
}

- (void)addFavoriteIfNeeded {
    if (!MyConfiguration.shared.enableQueryRecords) {
        return;
    }

    EZBaseQueryWindow *window = (EZBaseQueryWindow *)self.window;
    EZBaseQueryViewController *viewController = window.queryViewController;
    EZQueryModel *queryModel = viewController.queryModel;
    
    NSString *queryText = queryModel.queryText;
    if (queryText.length == 0) {
        return;
    }
    
    BOOL isFavorited = [QueryRecordManager.shared containsRecordWithQueryText:queryText
                                                                            in:RecordTypeFavorites];
    if (!isFavorited) {
        NSString *translatedResult = [viewController firstTranslatedText];
        EZQueryResult *result = [viewController firstTranslatedResult];
        // Save the direction captured by the displayed translation, not shared selectors.
        EZLanguage from = translatedResult.length && result.from.length ? result.from : queryModel.queryFromLanguage;
        EZLanguage to = translatedResult.length && result.to.length ? result.to : queryModel.queryTargetLanguage;
        [QueryRecordManager.shared addRecordWithQueryText:queryText
                                             fromLanguage:from
                                               toLanguage:to
                                         translatedResult:translatedResult
                                                      to:RecordTypeFavorites];
    }
}


/// Check if installed app according to bundle id array
- (BOOL)checkInstalledApp:(NSArray<NSString *> *)bundleIds {
    for (NSString *bundleId in bundleIds) {
        if ([[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bundleId]) {
            return YES;
        }
    }
    return NO;
}

@end
