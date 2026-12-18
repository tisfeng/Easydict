//
//  MainTabViewController.h
//  Easydict
//
//  Created by tisfeng on 2022/11/3.
//  Copyright © 2022 izual. All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import "EZLayoutManager.h"
#import "EZTitlebar.h"
#import "EZLanguageModel.h"

@class EZQueryModel;
@class EZQueryResult;
@class EZQueryService;

NS_ASSUME_NONNULL_BEGIN

@interface EZBaseQueryViewController : NSViewController

@property (nonatomic, copy) NSString *inputText;

@property (nonatomic, strong, readonly) EZQueryModel *queryModel;

@property (nonatomic, assign) EZWindowType windowType;
@property (nullable, nonatomic, weak) EZBaseQueryWindow *baseQueryWindow;

@property (nonatomic, strong, readonly) NSArray<EZQueryService *> *services;

@property (nonatomic, copy) void (^resizeWindowBlock)(void);

@property (nonatomic, readonly) BOOL canNavigateToPreviousQuery;
@property (nonatomic, readonly) BOOL canNavigateToNextQuery;

- (instancetype)initWithWindowType:(EZWindowType)type;

- (void)resetTableView:(nullable void (^)(void))completion;

/// Recreate the query model and rebind dependent managers for background OCR.
- (void)resetQueryModelForBackgroundOCR;

- (void)startQueryText:(nullable NSString *)text actionType:(EZActionType)actionType;
- (void)startOCRImage:(NSImage *)image actionType:(EZActionType)actionType autoQuery:(BOOL)autoQuery;
- (void)startOCRImage:(NSImage *)image
           actionType:(EZActionType)actionType
            autoQuery:(BOOL)autoQuery
        captureScreen:(nullable NSScreen *)captureScreen
         capturePoint:(CGPoint)capturePoint;

- (void)retryQueryWithLanguage:(EZLanguage)language;

/// Restore a saved query and its results. Returns whether the history position changed.
- (BOOL)showPreviousQuery;
- (BOOL)showNextQuery;

- (void)clearInput;
- (void)clearAll;

- (void)copyQueryText;

- (void)copyFirstTranslatedText;

/// Returns the first service result only when it belongs to the current query.
- (nullable EZQueryResult *)firstTranslatedResult;

/// Returns the translated text of the first service result, if available.
- (nullable NSString *)firstTranslatedText;

- (void)toggleTranslationLanguages;

- (void)focusInputTextView;

/// Cancel the pending auto-query-while-typing debounce.
- (void)cancelAutoQuery;

- (void)stopPlayingQueryText;
- (void)togglePlayQueryText;
- (void)togglePlayQueryText:(BOOL)playFlag;

/// Detect query text, and update select language cell.
- (void)detectQueryText:(nullable void (^)(NSString *language))completion;

/// Update query text, auto adjust ParagraphStyle.
- (void)updateQueryTextAndParagraphStyle:(NSString *)text actionType:(EZActionType)actionType;

- (void)scrollToEndOfTextView;

- (void)updateCellWithResult:(EZQueryResult *)result reloadData:(BOOL)reloadData;

- (void)disableReplaceTextButton;

- (void)receiveTitlebarAction:(EZTitlebarQuickAction)action;

- (void)updateActionType:(EZActionType)actionType;

/// Discard cached dictionary WebViews when the query window has been idle.
- (void)discardDictionaryWebViews;

@end

NS_ASSUME_NONNULL_END
