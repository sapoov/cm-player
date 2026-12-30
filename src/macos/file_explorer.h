#import "deck_renderer.h"

@interface FileExplorer : NSObject
@property (nonatomic) BOOL monochrome;
@property (nonatomic, copy) void (^openURLs)(NSArray<NSURL *> *urls);
@property (nonatomic, copy) void (^requestPath)(void);
@property (nonatomic, readonly) NSURL *directory;
- (instancetype)initWithRenderer:(SDL_Renderer *)renderer text:(DeckRenderer *)text;
- (void)navigateTo:(NSURL *)directory;
- (void)refresh;
- (BOOL)handleKey:(unichar)key modifiers:(NSEventModifierFlags)modifiers;
- (void)clickAt:(Clay_Vector2)point count:(NSInteger)count modifiers:(NSEventModifierFlags)modifiers;
- (void)scroll:(NSInteger)rows at:(Clay_Vector2)point;
- (void)layout;
- (void)draw:(const Clay_RenderCommand *)command;
- (void)drawScrollIndicator;
@end
