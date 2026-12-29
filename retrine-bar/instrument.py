# Adds timing lines to TabBar.x, for a measurement run only.
import sys
p=sys.argv[1]; s=open(p).read()
def r(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
r('static SGRBarState barState(','''static CFTimeInterval sgTLast; static NSMutableString *sgT;
static void sgMark(NSString *n) { CFTimeInterval t = CACurrentMediaTime(); [sgT appendFormat:@" %@=%.1f", n, (t - sgTLast) * 1000]; sgTLast = t; }
static void sgStart(NSString *n) {
    NSMutableString *mine = sgT = [NSMutableString stringWithFormat:@"[bartime] %@", n];
    CFTimeInterval from = sgTLast = CACurrentMediaTime();
    CFRunLoopObserverRef o = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, false, 2100000, ^(CFRunLoopObserverRef ob, CFRunLoopActivity a) {
        if (sgT == mine) sgMark(@"commit");
        fprintf(stderr, "%s total=%.1f\\n", mine.UTF8String, (CACurrentMediaTime() - from) * 1000);
    });
    CFRunLoopAddObserver(CFRunLoopGetMain(), o, kCFRunLoopCommonModes); CFRelease(o);
}
static SGRBarState barState(''')
r('    SGRBarState before = animated ?','    if (animated) sgStart(minimized ? @"minimize" : @"expand");\n    SGRBarState before = animated ?')
r('''        syncBar(stockBar, nil);
        if (change != sg_barChange) return;
        [host layoutIfNeeded];
        if (!minimized) {''','''        sgMark(@"state"); syncBar(stockBar, nil); sgMark(@"sync");
        if (change != sg_barChange) return;
        [host layoutIfNeeded]; sgMark(@"layout");
        if (!minimized) {''')
r('''            [host layoutIfNeeded];
        }
        if (!animated) SGRNow''','''            [host layoutIfNeeded]; sgMark(@"remeasure");
        }
        if (!animated) SGRNow''')
r('''        if (change != sg_barChange) return;
        handOver();
        sg_keepApart = NO;
        syncBar(stockBar, nil);''','''        if (change != sg_barChange) return;
        sgStart(@"settle"); handOver();
        sg_keepApart = NO;
        syncBar(stockBar, nil); sgMark(@"sync");''')
open(p,'w').write(s)
