#import <AppKit/AppKit.h>
#import <XCTest/XCTest.h>

// Invoked directly, never through Launch Services. The temporary .app supplies
// Pulsar's bundle identity so WebKit resolves the existing app-scoped store.
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSError *error = nil;
        NSBundle *tests = [NSBundle bundleWithPath:@(argv[1])];
        if (![tests loadAndReturnError:&error]) {
            NSLog(@"Unable to load snapshot tests: %@", error);
            return 2;
        }
        Class harness = NSClassFromString(@"PulsarTests.UISnapshotHarness");
        if (!harness) return 2;
        XCTestSuite *suite = [XCTestSuite testSuiteWithName:@"Read-only live artifact snapshots"];
        for (XCTest *test in [XCTestSuite testSuiteForTestCaseClass:harness].tests) {
            if ([test.name containsString:@"testLiveArtifactSurfaces"]) [suite addTest:test];
        }
        if (suite.testCaseCount != 1) return 2;
        NSLog(@"UI_SNAPSHOT_HOST bundle=%@; one read-only artifact test", NSBundle.mainBundle.bundleIdentifier);
        [suite runTest];
        NSLog(@"UI_SNAPSHOT_HOST executed=%lu failures=%lu", (unsigned long)suite.testRun.executionCount,
              (unsigned long)suite.testRun.totalFailureCount);
        return suite.testRun.totalFailureCount == 0 && suite.testRun.executionCount == 1 ? 0 : 1;
    }
}
