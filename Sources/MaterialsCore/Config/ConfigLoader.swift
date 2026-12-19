import Foundation

/// Injectable I/O hooks for deterministic configuration testing (DIP).
public struct ConfigLoadOptions: Sendable {
    public static let defaultConfigPaths: [String] = [
        "/etc/forge/default.yaml",
        "config/default.yaml",
    ]

    public let defaultPaths: [String]
    public let getenv: @Sendable (String) -> String?
    public let readFile: @Sendable (String) throws -> String

    public init(
        defaultPaths: [String] = Self.defaultConfigPaths,
        getenv: @escaping @Sendable (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        readFile: @escaping @Sendable (String) throws -> String = { path in
            try String(contentsOfFile: path, encoding: .utf8)
        }
    ) {
        self.defaultPaths = defaultPaths.isEmpty ? Self.defaultConfigPaths : defaultPaths
        self.getenv = getenv
        self.readFile = readFile
    }
}

extension Config {
    /// Resolves configuration using the ADR 0011 4-layer precedence:
    /// 1. `default.yaml` (`/etc/forge/default.yaml` -> `config/default.yaml`)
    /// 2. `CONFIG_FILE` YAML overlay
    /// 3. Explicit environment variables
    /// 4. `DATABASE_PASSWORD_FILE` secret file (trimmed)
    public static func load(options: ConfigLoadOptions = ConfigLoadOptions()) throws -> Config {
        var cfg = try loadYAMLBaseAndOverlay(options: options)
        try ConfigEnv.applyOverrides(onto: &cfg, getenv: options.getenv)
        try ConfigEnv.applySecretFiles(onto: &cfg, options: options)
        try ConfigValidator.finalizeAndValidate(&cfg)
        return cfg
    }

    /// Resolves only `server.port` (`default.yaml` -> `CONFIG_FILE` -> `PORT`)
    /// without reading or validating secrets so `--healthcheck` stays lightweight.
    public static func loadHealthcheckPort(options: ConfigLoadOptions = ConfigLoadOptions()) throws -> Int {
        var cfg = try loadYAMLBaseAndOverlay(options: options)
        try ConfigEnv.overrideInt(options.getenv, key: "PORT", dst: &cfg.server.port)
        try ConfigValidator.validatePort("server.port", cfg.server.port)
        return cfg.server.port
    }

    private static func loadYAMLBaseAndOverlay(options: ConfigLoadOptions) throws -> Config {
        let (defaultPath, rawDefault) = try readFirstExistingFile(
            paths: options.defaultPaths,
            readFile: options.readFile
        )
        var cfg = try ConfigYAML.decodeBase(source: defaultPath, raw: rawDefault)

        if let overlayPath = ConfigEnv.nonEmpty(options.getenv, "CONFIG_FILE") {
            let rawOverlay: String
            do {
                rawOverlay = try options.readFile(overlayPath)
            } catch {
                throw ConfigError.readFailed("read CONFIG_FILE '\(overlayPath)': \(error)")
            }
            try ConfigYAML.applyOverlay(source: overlayPath, raw: rawOverlay, onto: &cfg)
        }

        return cfg
    }

    private static func readFirstExistingFile(
        paths: [String],
        readFile: @Sendable (String) throws -> String
    ) throws -> (String, String) {
        for path in paths {
            do {
                let content = try readFile(path)
                return (path, content)
            } catch {
                if isFileNotFound(error) {
                    continue
                }
                throw ConfigError.readFailed("read default config '\(path)': \(error)")
            }
        }
        throw ConfigError.notFound(
            "default config file not found (searched: \(paths.joined(separator: ", ")))"
        )
    }

    private static func isFileNotFound(_ error: any Error) -> Bool {
        if case ConfigError.notFound = error {
            return true
        }
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOENT) {
            return true
        }
        return false
    }
}
