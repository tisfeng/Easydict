//
//  EZSelectLanguageCell.m
//  Easydict
//
//  Created by tisfeng on 2022/11/22.
//  Copyright © 2022 izual. All rights reserved.
//

#import "EZSelectLanguageCell.h"
#import "EZSelectLanguageButton.h"
#import "NSColor+MyColors.h"
#import "EZHoverButton.h"


@interface EZSelectLanguageCell ()

@property (nonatomic, strong) NSView *languageBarView;

@property (nonatomic, strong) EZSelectLanguageButton *fromLanguageButton;
@property (nonatomic, copy) EZLanguage fromLanguage;

@property (nonatomic, strong) EZHoverButton *transformButton;

@property (nonatomic, strong) EZSelectLanguageButton *toLanguageButton;
@property (nonatomic, copy) EZLanguage toLanguage;

@property (nonatomic, assign) BOOL isTranslating;

@end

@implementation EZSelectLanguageCell


- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self setup];
    }
    return  self;
}

- (void)setup {
    self.wantsLayer = YES;
    self.layer.cornerRadius = EZCornerRadius_8;
    
    NSView *languageBarView = [[NSView alloc] initWithFrame:self.bounds];
    [self addSubview:languageBarView];
    self.languageBarView = languageBarView;
    languageBarView.wantsLayer = YES;
    languageBarView.layer.cornerRadius = EZCornerRadius_8;
    [languageBarView executeLight:^(NSView *barView) {
        barView.layer.backgroundColor = [NSColor ez_titleBarBgLightColor].CGColor;
    } dark:^(NSView *barView) {
        barView.layer.backgroundColor = [NSColor ez_titleBarBgDarkColor].CGColor;

    }];
    languageBarView.mas_key = @"languageBarView";
    
    
    EZHoverButton *transformButton = [[EZHoverButton alloc] init];
    self.transformButton = transformButton;
    [languageBarView addSubview:transformButton];
    NSString *shortcut = @"⌘+T";
    NSString *toolTip = [NSString stringWithFormat:@"%@, %@", NSLocalizedString(@"toggle_languages", nil), shortcut];
    transformButton.toolTip = toolTip;
    transformButton.image = [NSImage imageNamed:@"transform"];
    
    [transformButton executeLight:^(EZHoverButton *transformButton) {
        transformButton.contentTintColor = NSColor.blackColor;
    } dark:^(EZHoverButton *transformButton) {
        transformButton.contentTintColor = NSColor.whiteColor;
    }];
    
    mm_weakify(self);
    [self.transformButton setClickBlock:^(EZButton *button) {
        mm_strongify(self);
        if (self.toggleTranslationLanguagesBlock) {
            self.toggleTranslationLanguagesBlock();
        } else {
            [self toggleTranslationLanguages];
        }
    }];
    transformButton.mas_key = @"transformButton";
    
    self.fromLanguageButton = [EZSelectLanguageButton mm_make:^(EZSelectLanguageButton *_Nonnull button) {
        [languageBarView addSubview:button];
        
        mm_weakify(self);
        [button setSelectedMenuItemBlock:^(EZLanguage selectedLanguage) {
            mm_strongify(self);
            self.queryModel.userSourceLanguage = selectedLanguage;
            
            if (![selectedLanguage isEqualToString:MyConfiguration.shared.fromLanguage]) {
                MyConfiguration.shared.fromLanguage = selectedLanguage;
                [self enterAction];
            }
        }];
    }];
    self.fromLanguageButton.mas_key = @"fromLanguageButton";
    
    self.toLanguageButton = [EZSelectLanguageButton mm_make:^(EZSelectLanguageButton *_Nonnull button) {
        [languageBarView addSubview:button];
        button.autoChineseSelectedTitle = @"自动选择";

        mm_weakify(self);
        [button setSelectedMenuItemBlock:^(EZLanguage selectedLanguage) {
            mm_strongify(self);
            self.queryModel.userTargetLanguage = selectedLanguage;
            
            if (![selectedLanguage isEqualToString:MyConfiguration.shared.toLanguage]) {
                MyConfiguration.shared.toLanguage = selectedLanguage;
                [self enterAction];
            }
        }];
    }];
    self.toLanguageButton.mas_key = @"toLanguageButton";
}

- (void)setFrameSize:(NSSize)newSize {
    BOOL widthChanged = fabs(newSize.width - self.width) >= EZLayoutGeometryTolerance_0_5;
    [super setFrameSize:newSize];
    // The language button margins in -updateConstraints are computed from the width.
    if (widthChanged) {
        [self setNeedsUpdateConstraints:YES];
    }
}

- (void)updateConstraints {
    [self.languageBarView mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.edges.equalTo(self);
    }];
    
    CGFloat transformButtonWidth = 26;
    [self.transformButton mas_remakeConstraints:^(MASConstraintMaker *make) {
        make.center.equalTo(self.languageBarView);
        make.width.height.mas_equalTo(transformButtonWidth);
    }];
    
    
    CGFloat halfWidth = (self.width - transformButtonWidth) / 2;
    CGFloat fromButtonMargin = (halfWidth - self.fromLanguageButton.buttonWidth) / 2;
    fromButtonMargin = MAX(fromButtonMargin, 0);
    CGFloat toButtonMargin = (halfWidth - self.toLanguageButton.buttonWidth) / 2;
    toButtonMargin = MAX(toButtonMargin, 0);

    [self.fromLanguageButton mas_updateConstraints:^(MASConstraintMaker *make) {
        make.centerY.equalTo(self.languageBarView);
        make.height.mas_equalTo(transformButtonWidth);
        make.right.lessThanOrEqualTo(self.transformButton.mas_left).offset(-fromButtonMargin);
    }];
    
    [self.toLanguageButton mas_updateConstraints:^(MASConstraintMaker *make) {
        make.centerY.equalTo(self.languageBarView);
        make.height.mas_equalTo(transformButtonWidth);
        make.left.greaterThanOrEqualTo(self.transformButton.mas_right).offset(toButtonMargin);
    }];
    
    [super updateConstraints];
}

- (void)setQueryModel:(EZQueryModel *)queryModel {
    _queryModel = queryModel;
    
    self.fromLanguageButton.selectedLanguage = queryModel.userSourceLanguage;
    if (!queryModel.hasUserSourceLanguage) {
        self.fromLanguageButton.autoSelectedLanguage = queryModel.queryFromLanguage;
    }
    
    self.toLanguageButton.selectedLanguage = queryModel.userTargetLanguage;
    if (!queryModel.hasUserTargetLanguage) {
        self.toLanguageButton.autoSelectedLanguage = queryModel.queryTargetLanguage;
    }
}

- (BOOL)canToggleTranslationLanguages {
    EZLanguage fromLang = self.queryModel.userSourceLanguage;
    EZLanguage toLang = self.queryModel.userTargetLanguage;
    if (fromLang.length == 0 || toLang.length == 0) {
        return NO;
    }
    return ![fromLang isEqualToString:toLang];
}

- (void)toggleTranslationLanguages {
    if (![self canToggleTranslationLanguages]) {
        return;
    }

    EZLanguage fromLang = self.queryModel.userSourceLanguage;
    EZLanguage toLang = self.queryModel.userTargetLanguage;

    MyConfiguration.shared.fromLanguage = toLang;
    MyConfiguration.shared.toLanguage = fromLang;

    [self.fromLanguageButton setSelectedLanguage:toLang];
    [self.toLanguageButton setSelectedLanguage:fromLang];

    [self enterAction];
}

// TODO: need to optimize. This should not use EZConfiguration directly.
- (void)enterAction {
    MMLogInfo(@"enterAction");
    
    [self setNeedsUpdateConstraints:YES];
    
    if (self.enterActionBlock) {
        self.enterActionBlock(MyConfiguration.shared.fromLanguage, MyConfiguration.shared.toLanguage);
    }
}

- (void)dealloc {
//    MMLogInfo(@"dealloc: %@", self);
}

@end
