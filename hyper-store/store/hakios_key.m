/*
 * hakios_key.m -- one row of ours on Apple's own account page in the App Store (12-25): the key file enrollment.snapshot, made once
 * on the owner's Mac, which opens protected apps (installerd, unfairplay). Choose it, replace it, or reset it.
 *
 * iOS 27's page is a list the App Store's own script makes (app.js, "AccountPageConstructionIntent"): its last section is
 * [Set Up Family, App Store Settings]. The script is given one more row there, a copy of the settings row with our title, icon and
 * link, so Apple's code draws it with the rest; the link is caught before it opens. Should the script not look like that any
 * more, nothing in it is changed and a row lies under the list instead (HKKeyRow).
 * installerd: KEYSTATUS -> "done present SECONDS" / "done absent"; KEYSET BASE64; KEYRESET. The key's bytes are never logged.
 */
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#import "hakios_store_ui.h"
#include "../common/hakios_text.h"

#define TAG_KEY   0x4b45
#define ROW_H     84.0
#define KEY_MAX   1400          /* a request line to installerd is 2 KB; the file is under 1 KB */

@interface HKKeyRow : UIControl <UIDocumentPickerDelegate>
@property (nonatomic, weak) UIViewController *page;
@property (nonatomic) BOOL present;
- (void)open;
@end

@implementation HKKeyRow
{
	UIView *_card;
	UILabel *_title, *_state;
}

- (instancetype)initWithFrame:(CGRect)f
{
	if ((self = [super initWithFrame:f]) != nil) {
		self.tag = TAG_KEY;
		self.backgroundColor = UIColor.systemGroupedBackgroundColor;
		_card = [UIView new];
		_card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
		_card.layer.cornerRadius = 26;
		_card.layer.cornerCurve = kCACornerCurveContinuous;
		_card.userInteractionEnabled = NO;
		_title = [UILabel new];
		_title.text = HTEXT(@"解密密钥", @"Decryption Key");
		_title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
		_state = [UILabel new];
		_state.font = _title.font;
		_state.textColor = UIColor.secondaryLabelColor;
		_state.textAlignment = NSTextAlignmentRight;
		[_card addSubview:_title];
		[_card addSubview:_state];
		[self addSubview:_card];
		[self addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
		self.isAccessibilityElement = YES;
		self.accessibilityTraits = UIAccessibilityTraitButton;
		self.accessibilityLabel = _title.text;
	}
	return self;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	_card.frame = CGRectMake(16, 12, self.bounds.size.width - 32, 52);
	CGFloat w = _card.bounds.size.width - 40;

	_title.frame = CGRectMake(20, 0, w * 0.64, 52);
	_state.frame = CGRectMake(20 + w * 0.64, 0, w * 0.36, 52);
}

- (void)refresh
{
	[self refresh:nil];
}

- (void)refresh:(void (^)(void))then
{
	__weak HKKeyRow *me = self;
	__block NSString *answer = nil;

	hakios_installer_talk(@"KEYSTATUS", ^(NSString *line) {
		if ([line hasPrefix:@"done"]) answer = line;
	}, ^(NSString *unreachable) {
		HKKeyRow *r = me;

		if (r == nil) return;
		r.present = [answer hasPrefix:@"done present"];
		r->_state.text = answer == nil ? HTEXT(@"未知", @"Unknown") :
		    r.present ? HTEXT(@"已安装", @"Installed") : HTEXT(@"未添加", @"Not Added");
		r.accessibilityValue = r->_state.text;
		if (then != nil) then();
	});
}

- (void)ask:(NSString *)request done:(NSString *)done
{
	__weak HKKeyRow *me = self;
	__block NSString *answer = nil;

	hakios_installer_talk(request, ^(NSString *line) {
		if ([line hasPrefix:@"done"] || [line hasPrefix:@"error "]) answer = line;
	}, ^(NSString *unreachable) {
		BOOL ok = [answer hasPrefix:@"done"];

		hakios_say(@"key: %@", ok ? @"changed" : @"not changed");
		hakios_alert(ok ? done : HTEXT(@"未更改密钥", @"The Key Was Not Changed"), ok ? nil : unreachable ?:
		    (answer.length > 6 ? [answer substringFromIndex:6] : HTEXT(@"安装服务未响应。", @"The installer gave no answer.")));
		[me refresh];
	});
}

- (void)open
{
	__weak HKKeyRow *me = self;

	[self refresh:^{ [me tapped]; }];
}

- (void)tapped
{
	UIAlertController *a = [UIAlertController alertControllerWithTitle:HTEXT(@"解密密钥", @"Decryption Key")
	    message:[NSString stringWithFormat:HTEXT(@"状态：%@", @"Status: %@"), _state.text]
	    preferredStyle:UIAlertControllerStyleAlert];

	[a addAction:[UIAlertAction actionWithTitle:self.present ? HTEXT(@"更换文件", @"Replace File") : HTEXT(@"选择文件", @"Choose File")
	    style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
		UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[ @"public.item" ]
		    inMode:UIDocumentPickerModeImport];

		p.delegate = self;
		[self.page presentViewController:p animated:YES completion:nil];
	}]];
	if (self.present) {
		[a addAction:[UIAlertAction actionWithTitle:HTEXT(@"还原密钥", @"Reset Key") style:UIAlertActionStyleDestructive
		    handler:^(UIAlertAction *x) {
			[self confirmReset];
		}]];
	}
	[a addAction:[UIAlertAction actionWithTitle:HTEXT(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
	[self.page presentViewController:a animated:YES completion:nil];
}

- (void)confirmReset
{
	UIAlertController *a = [UIAlertController alertControllerWithTitle:HTEXT(@"还原密钥？", @"Reset the Key?")
	    message:HTEXT(@"已安装的应用不受影响。要安装新的受保护应用，需要重新添加该文件。",
	    @"Apps already installed keep working. To install more protected apps you will need to add the file again.")
	    preferredStyle:UIAlertControllerStyleAlert];

	[a addAction:[UIAlertAction actionWithTitle:HTEXT(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
	[a addAction:[UIAlertAction actionWithTitle:HTEXT(@"还原", @"Reset") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
		[self ask:@"KEYRESET" done:HTEXT(@"密钥已还原", @"Key Reset")];
	}]];
	[self.page presentViewController:a animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)p didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
	NSURL *u = urls.firstObject;
	BOOL scoped = [u startAccessingSecurityScopedResource];
	NSNumber *size = nil;
	NSData *d = nil;

	[u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
	if (size != nil && size.longLongValue > 0 && size.longLongValue <= KEY_MAX) {
		d = [NSData dataWithContentsOfURL:u];
	}
	if (scoped) [u stopAccessingSecurityScopedResource];
	if (d.length == 0 || d.length > KEY_MAX) {
		hakios_alert(HTEXT(@"文件不正确", @"Not the Right File"), HTEXT(@"请选择 enrollment.snapshot。", @"Choose the file enrollment.snapshot."));
		return;
	}
	[self ask:[@"KEYSET " stringByAppendingString:[d base64EncodedStringWithOptions:0]] done:HTEXT(@"密钥已添加", @"Key Added")];
}
@end

static void
add_row(UIViewController *page)
{
	UIView *v = page.view;
	HKKeyRow *r = (HKKeyRow *)[v viewWithTag:TAG_KEY];

	if (![r isKindOfClass:HKKeyRow.class]) {
		r = [[HKKeyRow alloc] initWithFrame:CGRectZero];
		r.page = page;
		r.translatesAutoresizingMaskIntoConstraints = NO;
		UIEdgeInsets e = page.additionalSafeAreaInsets;
		CGFloat under = v.window.safeAreaInsets.bottom;

		e.bottom += ROW_H;
		page.additionalSafeAreaInsets = e;
		[v addSubview:r];
		[NSLayoutConstraint activateConstraints:@[
			[r.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
			[r.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
			[r.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
			[r.heightAnchor constraintEqualToConstant:ROW_H + under],
		]];
	}
	[v bringSubviewToFront:r];
	[r refresh];
}

static bool
is_account_page(UIViewController *c)
{
	const char *n = class_getName(c.class);

	return strstr(n, "AccountHubHosting") != NULL || strstr(n, "AccountPageHosting") != NULL || strcmp(n, "AppStore.AccountPageViewController") == 0;
}

/* ---- the row in Apple's list */

#define ROW_ICON  "lock.rectangle.on.rectangle"    /* iOS's own; its outline is ours in the App Store (install_icon) */
#define KEY_LINK  "hakios=key"          /* in the link of our row; the rest is the settings row's own link */

static bool in_list;                    /* the script has our row: no other one */

static bool
is_key_link(id url)
{
	return [url isKindOfClass:NSURL.class] && strstr([url absoluteString].UTF8String ?: "", KEY_LINK) != NULL;
}

static void
open_key(void)
{
	static HKKeyRow *row;
	dispatch_async(dispatch_get_main_queue(), ^{
		UIViewController *top = nil;

		for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
			for (UIWindow *w in [s isKindOfClass:UIWindowScene.class] ? ((UIWindowScene *)s).windows : @[]) {
				if (w.isKeyWindow || top == nil) top = w.rootViewController ?: top;
			}
		}
		while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
		if (top == nil || [top isKindOfClass:UIAlertController.class]) return;
		if (row == nil) row = [[HKKeyRow alloc] initWithFrame:CGRectZero];
		row.page = top;
		[row open];
	});
}

/* the script's text for our row: ASCII only (the file is mapped as such) */
static NSString *
js_string(NSString *t)
{
	NSMutableString *o = [NSMutableString stringWithString:@"\""];

	for (NSUInteger i = 0; i < t.length; i++) {
		unichar c = [t characterAtIndex:i];

		if (c < 0x20 || c > 0x7e || c == '"' || c == '\\') [o appendFormat:@"\\u%04x", c];
		else [o appendFormat:@"%c", (char)c];
	}
	[o appendString:@"\""];
	return o;
}

static NSString *
with_key_row(NSString *js)
{
	NSRegularExpression *family = [NSRegularExpression regularExpressionWithPattern:
	    @"\\{\\$kind:\"familySettings\",id:\"family-settings-row\"\\},([A-Za-z_$][A-Za-z0-9_$]*)\\]" options:0 error:nil];
	NSRange all = NSMakeRange(0, js.length);
	NSTextCheckingResult *m = [family firstMatchInString:js options:0 range:all];

	if (m == nil || [family numberOfMatchesInString:js options:0 range:all] != 1 || [js rangeOfString:@"app-store-settings-row"].location == NSNotFound) {
		return nil;
	}
	NSString *settings = [js substringWithRange:[m rangeAtIndex:1]];
	NSString *ours = [NSString stringWithFormat:@"{...%@,id:\"hakios-key-row\",title:%@,systemImage:\"" ROW_ICON "\","
	    "url:\"prefs:root=STORE&" KEY_LINK "\",accessibilityIdentifier:\"hakios.account.key\"}", settings, js_string(HTEXT(@"解密密钥", @"Decryption Key"))];
	NSMutableString *out = [js mutableCopy];
	NSUInteger end = NSMaxRange(m.range);
	/* signed out: the same settings row, alone in its section, a few hundred characters further on */
	NSRange alone = [js rangeOfString:[NSString stringWithFormat:@"([%@].filter(", settings] options:0
	    range:NSMakeRange(end, MIN((NSUInteger)600, js.length - end))];

	if (alone.location != NSNotFound) {
		[out insertString:[@"," stringByAppendingString:ours] atIndex:alone.location + 2 + settings.length];
	}
	[out insertString:[@"," stringByAppendingString:ours] atIndex:end - 1];
	return out;
}

static id (*old_mapped)(id, SEL, long, id, id, id, id, id *);
static id
w_mapped(id cls, SEL cmd, long type, id file, id url, id cache, id vm, id *error)
{
	if ([file isKindOfClass:NSURL.class] && [[file lastPathComponent] isEqualToString:@"app.js"]) {
		@autoreleasepool {
			NSString *js = [NSString stringWithContentsOfURL:file encoding:NSASCIIStringEncoding error:nil];
			NSString *ours = js != nil ? with_key_row(js) : nil;
			NSURL *to = [[NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject
			    URLByAppendingPathComponent:@"hakios-account-app.js"];

			if (ours != nil && [ours writeToURL:to atomically:YES encoding:NSASCIIStringEncoding error:nil]) {
				id script = old_mapped(cls, cmd, type, to, url, nil, vm, error);

				if (script != nil) {
					in_list = true;
					hakios_say(@"key: our row is in the account page's list");
					return script;
				}
			}
			hakios_say(@"key: the App Store's script was left alone (%@); the row goes under the list", js == nil ? @"not read" : ours == nil ? @"other text" : @"not taken");
		}
	}
	return old_mapped(cls, cmd, type, file, url, cache, vm, error);
}

/* the link of our row, wherever the App Store opens it */
static void
catch_link(const char *cls, SEL sel, bool meta)
{
	Class c = objc_getClass(cls);
	Method m = c != Nil ? (meta ? class_getClassMethod(c, sel) : class_getInstanceMethod(c, sel)) : NULL;

	if (m == NULL) return;
	IMP old = method_getImplementation(m);

	method_setImplementation(m, imp_implementationWithBlock(^uintptr_t(id self, id url, id a, void *b) {
		if (is_key_link(url)) {
			open_key();
			return 1;
		}
		return ((uintptr_t (*)(id, SEL, id, id, void *))old)(self, sel, url, a, b);
	}));
}

/*
 * ---- the row's icon: a padlock above a password field, drawn here (nobody's picture)
 *
 * The list takes only the name of a system symbol. A symbol is a small vector document its rendition hands out
 * (-[_CUIThemeVectorGlyphRendition svgDocument]); in this program, and for ROW_ICON alone, the first outline in it becomes ours and
 * the others empty. Size, colour and place in the row are then what Apple's code makes of any symbol. Without one of CoreSVG's
 * functions the symbol stays as it is.
 */
static void
add_stroke(CGMutablePathRef all, CGPathRef line, CGFloat width)
{
	CGPathRef o = CGPathCreateCopyByStrokingPath(line, NULL, width, kCGLineCapRound, kCGLineJoinRound, 10);

	CGPathAddPath(all, NULL, o);
	CGPathRelease(o);
}

/* 100 wide, 88 high, y down */
static CGPathRef
create_icon(void)
{
	CGMutablePathRef all = CGPathCreateMutable(), p = CGPathCreateMutable();

	CGPathAddRoundedRect(p, NULL, CGRectMake(3, 46, 94, 39), 10, 10);       /* the field */
	add_stroke(all, p, 5);
	CGPathRelease(p);
	p = CGPathCreateMutable();
	CGPathMoveToPoint(p, NULL, 24, 46);                                     /* the lock's body, behind the field */
	CGPathAddLineToPoint(p, NULL, 24, 35);
	CGPathAddArcToPoint(p, NULL, 24, 28, 31, 28, 7);
	CGPathAddLineToPoint(p, NULL, 69, 28);
	CGPathAddArcToPoint(p, NULL, 76, 28, 76, 35, 7);
	CGPathAddLineToPoint(p, NULL, 76, 46);
	CGPathMoveToPoint(p, NULL, 35, 28);                                     /* the shackle */
	CGPathAddLineToPoint(p, NULL, 35, 18);
	CGPathAddArc(p, NULL, 50, 18, 15, M_PI, 0, false);
	CGPathAddLineToPoint(p, NULL, 65, 28);
	add_stroke(all, p, 5);
	CGPathRelease(p);
	p = CGPathCreateMutable();
	for (int k = 0; k < 3; k++) {                                           /* three asterisks */
		for (int a = 0; a < 3; a++) {
			CGFloat x = 26 + 24 * k, t = M_PI / 2 + a * M_PI / 3, dx = 7.5 * cos(t), dy = 7.5 * sin(t);

			CGPathMoveToPoint(p, NULL, x - dx, 65.5 - dy);
			CGPathAddLineToPoint(p, NULL, x + dx, 65.5 + dy);
		}
	}
	add_stroke(all, p, 4);
	CGPathRelease(p);
	CGPathRef one = CGPathCreateCopyByNormalizing(all, false);              /* overlapping strokes, one outline */

	CGPathRelease(all);
	return one;
}

typedef const void *svg_t;
static struct {
	svg_t (*root)(svg_t), (*child)(svg_t, CFIndex), (*with_path)(CGPathRef);
	CFIndex (*children)(svg_t);
	CGPathRef (*shape)(svg_t);
	void (*set_path)(svg_t, svg_t), (*release_path)(svg_t);
} svg;

static void
shapes_of(svg_t node, NSMutableArray *nodes, NSMutableArray *paths, int depth)
{
	CGPathRef p = depth > 0 ? svg.shape(node) : NULL;
	CFIndex n = svg.children(node);

	if (p != NULL) {
		if (!CGPathIsEmpty(p)) {
			[nodes addObject:[NSValue valueWithPointer:node]];
			[paths addObject:(__bridge id)p];
		}
		CGPathRelease(p);
	}
	for (CFIndex i = 0; i < n && depth < 12; i++) {
		svg_t c = svg.child(node, i);

		if (c != NULL) shapes_of(c, nodes, paths, depth + 1);
	}
}

static void
redraw(svg_t doc)
{
	NSMutableArray *nodes = [NSMutableArray array], *paths = [NSMutableArray array];
	svg_t root = svg.root(doc);
	CGRect was = CGRectNull;

	if (root == NULL) return;
	shapes_of(root, nodes, paths, 0);
	for (id p in paths) was = CGRectUnion(was, CGPathGetPathBoundingBox((__bridge CGPathRef)p));
	if (nodes.count == 0 || was.size.width <= 0 || was.size.height <= 0) return;

	/* a symbol is cut at the box of its own outline (that size is in the catalog): ours goes inside it. Hence a symbol with a large box. */
	CGPathRef icon = create_icon();
	CGRect is = CGPathGetPathBoundingBox(icon);
	CGFloat s = 0.97 * MIN(was.size.height / is.size.height, was.size.width / is.size.width);
	CGAffineTransform t = CGAffineTransformMakeTranslation(CGRectGetMidX(was), CGRectGetMidY(was));

	t = CGAffineTransformScale(t, s, s);
	t = CGAffineTransformTranslate(t, -CGRectGetMidX(is), -CGRectGetMidY(is));
	CGPathRef placed = CGPathCreateCopyByTransformingPath(icon, &t);
	CGMutablePathRef none = CGPathCreateMutable();

	CGPathMoveToPoint(none, NULL, CGRectGetMidX(was), CGRectGetMidY(was));
	CGPathCloseSubpath(none);
	for (NSUInteger i = 0; i < nodes.count; i++) {
		svg_t p = svg.with_path(i == 0 ? placed : none);

		if (p != NULL) {
			svg.set_path([nodes[i] pointerValue], p);
			svg.release_path(p);
		}
	}
	static int said;
	if (said++ < 3) {
		hakios_say(@"key: icon drawn into %lu outline(s), box %.0fx%.0f, scale %.2f",
		    (unsigned long)nodes.count, was.size.width, was.size.height, s);
	}
	CGPathRelease(icon);
	CGPathRelease(placed);
	CGPathRelease(none);
}

static void
install_icon(void)
{
	void *h = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY);
	Class c = objc_getClass("_CUIThemeVectorGlyphRendition");
	SEL sel = sel_registerName("svgDocument"), name = sel_registerName("name");
	Method m = c != Nil ? class_getInstanceMethod(c, sel) : NULL;

	if (h == NULL || m == NULL || !class_respondsToSelector(c, name)) return;
	*(void **)&svg.root = dlsym(h, "CGSVGDocumentGetRootNode");
	*(void **)&svg.child = dlsym(h, "CGSVGNodeGetChildAtIndex");
	*(void **)&svg.children = dlsym(h, "CGSVGNodeGetChildCount");
	*(void **)&svg.shape = dlsym(h, "CGSVGShapeNodeCreateCGPath");
	*(void **)&svg.with_path = dlsym(h, "CGSVGPathCreateWithCGPath");
	*(void **)&svg.set_path = dlsym(h, "CGSVGShapeNodeSetPath");
	*(void **)&svg.release_path = dlsym(h, "CGSVGPathRelease");
	for (size_t i = 0; i < sizeof(svg) / sizeof(void *); i++) {
		if (((void **)&svg)[i] == NULL) {
			hakios_say(@"key: CoreSVG has not all the functions: the icon is the system's");
			return;
		}
	}
	svg_t (*old)(id, SEL) = (svg_t (*)(id, SEL))method_getImplementation(m);

	class_replaceMethod(c, sel, imp_implementationWithBlock(^svg_t(id self) {
		static char done;
		svg_t doc = old(self, sel);

		if (doc == NULL) return doc;
		NSString *n = ((id (*)(id, SEL))objc_msgSend)(self, name);

		if (![n isKindOfClass:NSString.class] || ![n hasPrefix:@ROW_ICON]) return doc;
		if (![n isEqualToString:@ROW_ICON] && ![n isEqualToString:@ROW_ICON ".svg"]) return doc;
		@synchronized (c) {
			id d = (__bridge id)doc;

			if (objc_getAssociatedObject(d, &done) == nil) {
				objc_setAssociatedObject(d, &done, @YES, OBJC_ASSOCIATION_RETAIN);
				redraw(doc);
			}
		}
		return doc;
	}), method_getTypeEncoding(m));
}

void
hakios_key_install(void)
{
	SEL sel = @selector(viewDidAppear:);
	Method m = class_getInstanceMethod(UIViewController.class, sel);
	void (*old)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))method_getImplementation(m);
	Method s = class_getClassMethod(objc_getClass("JSScript"),
	    sel_registerName("scriptOfType:memoryMappedFromASCIIFile:withSourceURL:andBytecodeCache:inVirtualMachine:error:"));

	method_setImplementation(m, imp_implementationWithBlock(^(UIViewController *self, BOOL animated) {
		old(self, sel, animated);
		if (!in_list && is_account_page(self)) add_row(self);
	}));
	if (s != NULL) {
		install_icon();
		old_mapped = (id (*)(id, SEL, long, id, id, id, id, id *))method_getImplementation(s);
		method_setImplementation(s, (IMP)w_mapped);
	}
	catch_link("UIApplication", sel_registerName("openURL:options:completionHandler:"), false);
	catch_link("UIScene", sel_registerName("openURL:options:completionHandler:"), false);
	catch_link("LSApplicationWorkspace", sel_registerName("openSensitiveURL:withOptions:"), false);
	catch_link("LSApplicationWorkspace", sel_registerName("openSensitiveURL:withOptions:error:"), false);
}
