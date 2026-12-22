import Foundation
import WebKit

/// Keeps each page's JavaScript heap closer to the memory it actually uses.
///
/// Since late 2024 JavaScriptCore lets a page's heap grow to about four times
/// its live size between collections on Macs with 16 GB or more (its
/// "aggressive" growth mode). Long-lived web apps such as Gmail, ChatGPT and
/// dashboards then sit on hundreds of megabytes of garbage. Telling
/// JavaScriptCore the Mac has at most 8 GB (`forceRAMSize`) restores its
/// classic growth instead: 2x while a page is under 2 GB, 1.5x to 4 GB, 1.24x
/// beyond. 8 GB rather than less keeps its critical-memory mode, which
/// collects much more often, out of reach below 6.4 GB per page.
///
/// Measured on a page holding 200 MB of live objects while churning garbage:
/// 554-838 MB with WebKit's defaults, 253 MB tuned, in the same run time.
///
/// Barc's own WebKit takes the options on the process pool and hands them to
/// every content process as it is created, so its pool can keep one spare
/// process ready. A page that takes the spare skips about 125 ms of process
/// launch, for about 10 MB. WebKit drops the spare under memory pressure.
///
/// Apple's WebKit reads `JSC.config` from the pool's JavaScript configuration
/// directory instead. The `__XPC_JSC_` environment route works only when set
/// before Barc itself launches, and every `WKWebViewConfiguration` has its own
/// pool, so the directory is set on each configuration rather than once.
///
/// A pool carrying the directory must never prewarm. WebKit hands a content
/// process its `JSC.config` along with its data store, and a prewarmed process
/// gets its data store only when it is taken, after JavaScriptCore has already
/// started. Parsing the file then crashes the process (`EXC_BREAKPOINT` in
/// `JSC::ConfigFile::parse`). WebKit turns prewarming on after a tab's first
/// process swap, so the crash came at the second, on a navigation still
/// provisional: WebKit tells no delegate, and the old page simply stays on
/// screen. Signing in to FreeAgent with Google did exactly that.
@MainActor
enum JavaScriptMemoryTuning {
    typealias Options = [(key: String, value: String)]

    /// The most memory JavaScriptCore is told the Mac has.
    static let ramSizeCap: UInt64 = 2 << 30
    /// Tighter RAM ceiling in minimal-RAM mode so giant SPAs (ClickUp, Figma,
    /// Linear) enter JSC's critical GC threshold at ~512 MB instead of ~1 GB.
    static let minimalRAMSizeCap: UInt64 = 1 << 30

    /// JavaScriptCore options written to `JSC.config`.
    /// In minimal-RAM mode, disabling top-tier FTL/OMG JITs, tightening GC
    /// headroom, and raising the DFG warm-up threshold cut tens to hundreds of
    /// megabytes of speculative compiler IR and JS heap slack on giant SPAs.
    static func options(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        disableFTLJIT: Bool = Settings.shared.minimalRAMMode
    ) -> Options {
        let cap = disableFTLJIT ? minimalRAMSizeCap : ramSizeCap
        var opts: Options = [("forceRAMSize", String(min(physicalMemory, cap)))]
        if disableFTLJIT {
            opts.append(("useFTLJIT", "false"))
            opts.append(("useOMGJIT", "false"))
            opts.append(("numberOfDFGCompilerThreads", "1"))
            opts.append(("concurrentGCMaxHeadroom", "1.15"))
            opts.append(("thresholdForOptimizeAfterWarmUp", "2500"))
            opts.append(("maximumOptimizationCandidateBytecodeCost", "20000"))
        }
        return opts
    }

    private static let directorySelector = Selector(("_setJavaScriptConfigurationDirectory:"))
    private static let optionsSelector = Selector(("_setJavaScriptOptions:"))
    private static let warmSelector = Selector(("_warmInitialProcess"))
    private static let allocate = Selector(("alloc"))
    private static let poolInitialiser = Selector(("_initWithConfiguration:"))
    private static let prewarmingKey = "prewarmsProcessesAutomatically"
    private static let processCacheKey = "usesWebProcessCache"

    /// The pools made here, the only ones allowed to carry options.
    private static let tunedPools = NSHashTable<WKProcessPool>.weakObjects()
    /// Single pool reused across tabs, so WebKit can share content processes
    /// and one spare serves them all.
    private static var sharedTunedPool: WKProcessPool?

    /// True when this WebKit takes the options on the pool, which is what
    /// makes a spare process safe.
    static let poolsTakeOptions = WKProcessPool.instancesRespond(to: optionsSelector)

    /// Nil outside a bundled app: under `swift test` `AppPaths` falls back to
    /// the real Barc's folder, and a test must never write into a real profile.
    static var defaultDirectory: URL? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return AppPaths.supportDirectory.appending(path: "JavaScriptCore", directoryHint: .isDirectory)
    }

    /// The file JavaScriptCore parses: one `jscOptions` block for every process.
    static func configuration(_ options: Options) -> String {
        "jscOptions {\n" + options.map { "    \($0.key)=\($0.value)\n" }.joined() + "}\n"
    }

    /// The directory pages should read, written fresh when the setting is on.
    /// Nil when it is off or the file cannot be written: pages then keep
    /// WebKit's defaults, which is always safe.
    private static var preparedDirectory: URL?
    private static var preparedFor: Bool?

    static func prepare(enabled: Bool, options: Options = Self.options(),
                        directory: URL? = defaultDirectory) -> URL? {
        guard enabled, let directory else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "JSC.config")
            let contents = Data(configuration(options).utf8)
            if (try? Data(contentsOf: file)) != contents { try contents.write(to: file, options: .atomic) }
            return directory
        } catch {
            return nil
        }
    }

    /// The same options as WebKit's pool takes them: `name=value`, separated by
    /// spaces.
    static func poolOptions(_ options: Options) -> String {
        options.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    /// Points a configuration's process pool at the tuned options, or clears
    /// them. Content processes started for this configuration read them.
    static func apply(to configuration: WKWebViewConfiguration, enabled: Bool = Settings.shared.compactsJavaScriptMemory) {
        if poolsTakeOptions {
            apply(options: enabled ? options() : [], to: configuration.processPool)
            return
        }
        if preparedFor != enabled {
            preparedDirectory = prepare(enabled: enabled)
            preparedFor = enabled
        }
        apply(directory: preparedDirectory, to: configuration.processPool)
    }

    /// Sets the options on a pool made here. WebKit ignores a value the pool
    /// already has, and replaces the spare process when it changes.
    static func apply(options: Options, to pool: WKProcessPool) {
        guard poolsTakeOptions, tunedPools.contains(pool) else { return }
        pool.perform(optionsSelector, with: poolOptions(options) as NSString)
    }

    /// Refuses a directory for any pool that can prewarm. Such a page keeps
    /// WebKit's defaults, which is always safe.
    static func apply(directory: URL?, to pool: WKProcessPool) {
        guard pool.responds(to: directorySelector),
              directory == nil || (tunedPools.contains(pool) && !poolsTakeOptions) else { return }
        pool.perform(directorySelector, with: directory)
    }

    /// Gives a configuration Barc is building the shared pool that carries the
    /// options. Reusing one pool across configurations lets WebKit coalesce
    /// processes instead of leaking one WebProcessCache per tab.
    /// Only for new configurations: one WebKit passes for `window.open` has to
    /// keep its opener's pool, and WebKit throws if the two differ.
    static func installProcessPool(in configuration: WKWebViewConfiguration,
                                   enabled: Bool = Settings.shared.compactsJavaScriptMemory) {
        guard enabled, let pool = sharedPool() else { return }
        configuration.processPool = pool
    }

    /// Returns the shared pool, creating it once.
    static func sharedPool() -> WKProcessPool? {
        if let existing = sharedTunedPool { return existing }
        let pool = makePool()
        sharedTunedPool = pool
        return pool
    }

    /// Starts the spare content process and the GPU process, so they boot while
    /// the window is being built. Called first thing at launch; every page after
    /// that starts the next spare itself.
    static func warm(enabled: Bool = Settings.shared.compactsJavaScriptMemory) {
        guard enabled, poolsTakeOptions, let pool = sharedPool() else { return }
        apply(options: options(), to: pool)
        if pool.responds(to: warmSelector) { pool.perform(warmSelector) }
    }

    /// A pool like WebKit's default in every way but process caching and
    /// prewarming, or nil where this WebKit cannot make one. Prewarming has to
    /// be set explicitly: left unset, WebKit turns it on by itself after a
    /// process swap.
    static func makePool(prewarms: Bool = poolsTakeOptions) -> WKProcessPool? {
        guard WKProcessPool.instancesRespond(to: poolInitialiser),
              let settings = (NSClassFromString("_WKProcessPoolConfiguration") as? NSObject.Type)?.init(),
              settings.responds(to: Selector((prewarmingKey))) else { return nil }
        settings.setValue(prewarms && poolsTakeOptions, forKey: prewarmingKey)
        // Stop WebKit from keeping closed/unloaded WebContent processes cached
        // in RAM for 30 minutes after a tab sleeps.
        if settings.responds(to: Selector((processCacheKey))) {
            settings.setValue(false, forKey: processCacheKey)
        }
        // `alloc`'s reference is the one the initialiser consumes.
        guard let allocated = (WKProcessPool.self as AnyObject).perform(allocate)?.takeUnretainedValue(),
              let pool = allocated.perform(poolInitialiser, with: settings)?.takeRetainedValue() as? WKProcessPool
        else { return nil }
        tunedPools.add(pool)
        return pool
    }
}
