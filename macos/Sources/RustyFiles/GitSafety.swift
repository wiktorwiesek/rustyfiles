import Foundation

/// A folder you browse can't run its own code just because you looked at it. A repository that
/// came in a zip or a clone brings its own `.git/config` and `.gitattributes`, and git runs the
/// programs named there during plain reads: `core.fsmonitor` on every `status`, a filter driver's
/// clean or process command when `status` re-hashes a changed file, a `textconv` or external
/// diff when something shows a change, the hooks in `core.hooksPath`/`.git/hooks` when the index
/// is rewritten (`post-index-change`), and in a partial clone a lazy fetch that runs the remote's
/// `uploadpack` or `sshCommand`.
///
/// Every read (the Git bar, the status column, the commit sheet's lists) switches these off.
/// A change the user asks for by name (stage, commit, fetch, pull, push, switch branch) is what git
/// does in a terminal: the repository's hooks and filters are part of it, as they are for the
/// person who clones and commits there. Only `core.fsmonitor`, which is a speed-up and nothing
/// the user asked for, stays off for those as well.
/// Adapted from Strata Files (MIT): the list of switches, and the filter-driver override.
enum GitSafety {
    /// For every read: no fsmonitor command, no hooks, no transport, no pager, no external diff.
    /// `-c` settings also reach any git that call starts itself (a submodule's status).
    static let readArguments = [
        "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never",
        "-c", "core.pager=cat", "-c", "diff.external=",
        // `git log` (the commit sheet) would verify a signed commit by running the repository's gpg.program / gpg.ssh.program
        "-c", "log.showSignature=false",
    ]

    /// For changes the user asked for.
    static let explicitArguments = ["-c", "core.fsmonitor=false"]

    /// The environment git gets: not the one of a repository we were started from, no prompt nobody
    /// could answer, and for a read no lazy fetch, no transport, no external diff, no pager.
    static func environment(_ base: [String: String], explicit: Bool) -> [String: String] {
        var env = base
        // an inherited GIT_DIR (started from a hook or a git alias) must not point us at another repository,
        // nor inherited config overrides undo what the arguments switch off
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR",
                    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"] { env[key] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"
        if !explicit {
            for key in ["GIT_EXTERNAL_DIFF", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "SSH_ASKPASS", "GIT_PROXY_COMMAND"] { env[key] = nil }
            env["GIT_NO_LAZY_FETCH"] = "1"
            // an empty allow-list permits no transport, and a repository's own `protocol.<name>.allow` can't override it
            env["GIT_ALLOW_PROTOCOL"] = ""
            env["GIT_PAGER"] = "cat"
            env["LC_ALL"] = "C"
        }
        return env
    }

    /// The configured filter drivers (`filter.<name>.clean|smudge|process`) and diff drivers
    /// (`diff.<name>.textconv|command`) of the repository in `dir`, as `-c` settings that empty them.
    /// Config and `.gitattributes` choose a driver by name; nothing but emptying it stops git from running it.
    /// nil when they can't be listed: the caller then doesn't run git there.
    static func driverOverrides(in dir: URL, git: URL) -> [String]? {
        let pattern = #"^(filter\..*\.(clean|smudge|process)|diff\..*\.(textconv|command))$"#
        let listing = GitRepo.execute(["--no-optional-locks", "-c", "core.fsmonitor=false", "config", "--includes", "--name-only", "-z", "--get-regexp", pattern],
                                      program: git, in: dir, environment: environment(ProcessInfo.processInfo.environment, explicit: false))
        // exit status 1 just means that none is configured anywhere
        if listing.status == 1 { return [] }
        guard listing.status == 0 else { return nil }
        return overrides(fromNames: listing.output)
    }

    /// The `-c` settings for the keys in `output` (NUL-separated). Names git compares as bytes stay distinct
    /// (Swift's string equality would fold canonically equivalent spellings); a name `-c` can't carry is refused.
    static func overrides(fromNames output: Data) -> [String]? {
        var seen = Set<Data>()
        var args: [String] = []
        for field in output.split(separator: 0, omittingEmptySubsequences: true) {
            guard let key = String(data: Data(field), encoding: .utf8), !key.contains("="), !key.contains("\n"),
                  let firstDot = key.firstIndex(of: "."), let lastDot = key.lastIndex(of: "."), firstDot != lastDot else { return nil }
            guard seen.insert(Data(field)).inserted else { continue }
            let section = key[..<firstDot], driver = key[key.index(after: firstDot)..<lastDot]
            args += ["-c", key + "="]
            // git must also stop requiring a disabled filter, or hashing a changed file fails
            if section == "filter" { args += ["-c", "filter.\(driver).required=false"] }
        }
        return args
    }
}
