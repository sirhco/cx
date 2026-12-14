//! Commands and file names that cx asks about even when a rule or an approval allows them. A
//! guard against accidents: a command can always be written so that it is not recognised.
const std = @import("std");
const command = @import("command.zig");
const isOneOf = command.isOneOf;

/// What is dangerous in the line, for the prompt; null when nothing is.
pub fn ofLine(line: command.Line) ?[]const u8 {
    for (line.every) |c| {
        if (ofCommand(c.words, c.words, c.piped)) |what| return what;
        if (c.bare) |words| if (ofCommand(words, c.words, c.piped)) |what| return what;
    }
    return if (line.cut) "too long to check" else null;
}

/// `written`: the same words with what is expanded in them, or `words` itself.
fn ofCommand(words: []const []const u8, written: []const []const u8, piped: bool) ?[]const u8 {
    if (words.len == 0) return null;
    const p = command.baseName(words[0]);
    const args = words[1..];
    if (isOneOf(&.{ "sudo", "doas", "su" }, p)) return "runs as another user";
    if (std.mem.startsWith(u8, p, "mkfs")) return "mkfs";
    if (std.mem.eql(u8, p, "rm") and option(args, written[1..], "rR", "--recursive") and option(args, written[1..], "f", "--force")) return "rm -rf";
    if (std.mem.eql(u8, p, "dd")) for (args) |a| if (std.mem.startsWith(u8, a, "of=/dev/") and !std.mem.eql(u8, a, "of=/dev/null")) return "dd to a device";
    if (std.mem.eql(u8, p, "chmod")) if (chmodMode(args)) |m| if (opensToAll(m)) return "chmod for everybody";
    // Only as written: `x | while read f; do bash "$f"; done` is ordinary.
    if (piped and words.ptr == written.ptr and command.isShell(p) and command.shellArgs(args).reads_input) return "a shell runs what it is sent";
    if (std.mem.eql(u8, p, "git")) return ofGit(args, written[1..]);
    if (std.mem.eql(u8, p, "find") and findDeletes(args)) return "find -delete";
    return null;
}

/// What takes the next word in every `find` that knows it; also `-newerXY`.
const find_values = [_][]const u8{
    "-amin",  "-anewer", "-atime",  "-Bmin",       "-Bnewer",    "-Btime",     "-cmin",      "-cnewer",   "-ctime",
    "-flags", "-fls",    "-fprint", "-fprint0",    "-fstype",    "-gid",       "-group",     "-ilname",   "-iname",
    "-inum",  "-ipath",  "-iregex", "-iwholename", "-links",     "-lname",     "-maxdepth",  "-mindepth", "-mmin",
    "-mtime", "-name",   "-path",   "-perm",       "-printf",    "-regex",     "-regextype", "-samefile", "-size",
    "-type",  "-uid",    "-used",   "-user",       "-wholename", "-xattrname", "-xtype",
};

fn findDeletes(args: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-delete")) return true;
        if (isOneOf(&find_values, a) or std.mem.startsWith(u8, a, "-newer")) {
            i += 1;
        } else if (std.mem.eql(u8, a, "-fprintf")) {
            i += 2;
        } else if (command.findCommandEnd(args, i)) |end| i = end; // a command, judged by itself
    }
    return false;
}

/// Whether `a` can be short options of a program that has the options `all`. `$tmp-files`
/// without what is expanded only looks like some.
fn isShort(a: []const u8, written: []const u8, all: []const u8) bool {
    if (a.len < 2 or a[0] != '-' or a[1] == '-') return false;
    return std.mem.eql(u8, a, written) or std.mem.indexOfNone(u8, a[1..], all) == null;
}

/// An option of `rm`: a short one from `letters`, alone or bundled, or the long one.
fn option(args: []const []const u8, written: []const []const u8, letters: []const u8, long: []const u8) bool {
    for (args, written) |a, w| {
        if (std.mem.eql(u8, a, "--")) return false;
        // Programs take any beginning of an option that is clear.
        if (a.len > 2 and std.mem.startsWith(u8, long, a)) return true;
        if (isShort(a, w, "rRfivdIPx") and std.mem.indexOfAny(u8, a[1..], letters) != null) return true;
    }
    return false;
}

/// The first operand. `-x` is a mode too; with `--reference` there is none.
fn chmodMode(args: []const []const u8) ?[]const u8 {
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--ref")) return null;
        // An empty one was expanded to nothing.
        if (a.len == 0 or (a[0] == '-' and (a.len == 1 or std.mem.indexOfScalar(u8, "rwxXstugo", a[1]) == null))) continue;
        return a;
    }
    return null;
}

fn opensToAll(mode: []const u8) bool {
    if (std.mem.endsWith(u8, mode, "777") and std.mem.trimStart(u8, mode, "0").len <= 4) return true;
    var parts = std.mem.splitScalar(u8, mode, ',');
    while (parts.next()) |x| {
        const at = std.mem.indexOfAny(u8, x, "+=") orelse continue;
        const who = x[0..at];
        const everybody = std.mem.indexOfAny(u8, who, "ao") != null and std.mem.indexOfNone(u8, who, "ugoa") == null;
        if (everybody and std.mem.indexOfScalar(u8, x[at..], 'w') != null) return true;
    }
    return false;
}

/// The words from the subcommand on.
pub fn gitSubcommand(args: []const []const u8) []const []const u8 {
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (gitOptionTakesWord(args[i])) i += 1;
    }
    return args[@min(i, args.len)..];
}

/// Whether the value of this option before git's subcommand is the next word.
pub fn gitOptionTakesWord(arg: []const u8) bool {
    return isOneOf(&.{ "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env", "--attr-source" }, arg);
}

fn ofGit(all: []const []const u8, written: []const []const u8) ?[]const u8 {
    var args = gitSubcommand(all);
    // What was expanded to nothing is no word.
    while (args.len > 0 and args[0].len == 0) args = gitSubcommand(args[1..]);
    if (args.len == 0) return null;
    if (std.mem.eql(u8, args[0], "clean")) {
        const deletes = cleansUnforced(all[0 .. all.len - args.len]) or cleanForced(args[1..], written[written.len - args.len + 1 ..]);
        return if (deletes) "git clean -f" else null;
    }
    if (!std.mem.eql(u8, args[0], "push")) return null;
    var options = true;
    for (args[1..], written[written.len - args.len + 1 ..]) |a, w| {
        if (a.len == 0) continue;
        if (options and std.mem.eql(u8, a, "--")) {
            options = false;
        } else if (options and a[0] == '-') {
            if (std.mem.startsWith(u8, a, "--")) {
                // git takes any beginning of an option that is clear.
                for ([_][]const u8{ "--force", "--force-with-lease", "--mirror", "--delete" }) |o| {
                    const name = a[0 .. std.mem.indexOfScalar(u8, a, '=') orelse a.len];
                    if (name.len > 3 and std.mem.startsWith(u8, o, name)) return "git push that overwrites or deletes";
                }
            } else if (isShort(a, w, "fdnquv46")) {
                // What follows `o` is its value.
                const letters = a[1 .. std.mem.indexOfScalar(u8, a, 'o') orelse a.len];
                if (std.mem.indexOfAny(u8, letters, "fd") != null) return "git push that overwrites or deletes";
            }
            // `$b:main` is ordinary, though it deletes when `$b` is empty.
        } else if (a[0] == '+' or w[0] == ':') return "git push that overwrites or deletes";
    }
    return null;
}

/// `-n` beside it makes no difference here: a later `--no-dry-run` takes it back.
fn cleanForced(args: []const []const u8, written: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return false;
        if (std.mem.startsWith(u8, a, "--")) {
            // git takes any beginning of an option that is clear.
            if (std.mem.startsWith(u8, "--force", a)) return true;
            if (std.mem.startsWith(u8, "--exclude", a)) i += 1;
        } else if (isShort(a, written[i], "dfinqxXe")) {
            // What follows `e` is its value, or else the next word is.
            const e = std.mem.indexOfScalar(u8, a, 'e') orelse a.len;
            if (std.mem.indexOfScalar(u8, a[0..e], 'f') != null) return true;
            if (e + 1 == a.len) i += 1;
        }
    }
    return false;
}

/// Whether git's options before `clean` let it delete without `-f`.
fn cleansUnforced(options: []const []const u8) bool {
    for (options, 0..) |o, i| {
        const key = "clean.requireForce=";
        const next = if (i + 1 < options.len) options[i + 1] else "";
        if (std.mem.eql(u8, o, "-c") and std.ascii.startsWithIgnoreCase(next, key)) {
            for ([_][]const u8{ "true", "yes", "on", "1" }) |v| {
                if (std.ascii.eqlIgnoreCase(next[key.len..], v)) break;
            } else return true;
        }
        // The value is in a variable.
        const from_env = if (std.mem.eql(u8, o, "--config-env")) next else if (std.mem.cutPrefix(u8, o, "--config-env=")) |v| v else "";
        if (std.ascii.startsWithIgnoreCase(from_env, key)) return true;
    }
    return false;
}

/// Names of secret files, for `secretFile` and the test of the documentation.
pub const secret = struct {
    pub const names = [_][]const u8{ ".env", ".netrc", ".git-credentials", ".pypirc" };
    /// Not secret, though they start with `.env.`.
    pub const examples = [_][]const u8{ ".env.example", ".env.sample", ".env.template" };
    pub const endings = [_][]const u8{ ".pem", ".key" };
    /// Beginnings; with `.pub` at the end it is the public part.
    pub const keys = [_][]const u8{ "id_rsa", "id_ecdsa", "id_ed25519" };
    /// Files and folders in the user's home folder.
    pub const in_home = [_][]const u8{ ".npmrc", ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".config/gcloud", ".config/gh" };
};

/// Whether a path names a file that usually holds secrets. `home`: the user's home folder.
pub fn secretFile(path: []const u8, home: ?[]const u8) bool {
    const name = command.baseName(std.mem.trimEnd(u8, path, "/"));
    const is = std.ascii.eqlIgnoreCase;
    const starts = std.ascii.startsWithIgnoreCase;
    const ends = std.ascii.endsWithIgnoreCase;
    for (secret.names) |n| if (is(name, n)) return true;
    for (secret.examples) |n| if (is(name, n)) return false;
    // With a glob character it can be `.env` or one of these: `.env*`, `.env?`, `.env[.]local`.
    if (starts(name, ".env") and name.len > 4 and std.mem.indexOfScalar(u8, ".*?[", name[4]) != null) return true;
    for (secret.endings) |n| if (ends(name, n)) return true;
    for (secret.keys) |n| if (starts(name, n)) return !ends(name, ".pub");
    const h = std.mem.trimEnd(u8, home orelse return false, "/");
    if (path.len <= h.len or !starts(path, h) or path[h.len] != '/') return false;
    const rest = path[h.len + 1 ..];
    for (secret.in_home) |d|
        if (starts(rest, d) and (rest.len == d.len or rest[d.len] == '/')) return true;
    return false;
}

test "R11: dangerous commands" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for (dangerous) |t| if (ofLine(try command.all(a, t)) == null) {
        std.debug.print("not dangerous: {s}\n", .{t});
        return error.TestFailed;
    };
    for (harmless) |t| if (ofLine(try command.all(a, t))) |why| {
        std.debug.print("dangerous: {s} ({s})\n", .{ t, why });
        return error.TestFailed;
    };
}

const dangerous = [_][]const u8{
    "time A=1 rm -rf x",
    "(bash) <<E\nrm -rf x\nE",
    "while read l; do bash; done <<E\nrm -rf x\nE",
    "{ bash; } <<E\nrm -rf x\nE",
    "bash -c bash <<E\nrm -rf x\nE",
    "((x = 1 << 2))\nrm -rf y\n2",
    "echo $((1 <<\n2))\nrm -rf y\n2))",
    "echo \r#; rm -rf x",
    "cat <<EOF\nEO\\\nF\nrm -rf x\nEOF",
    "echo \"`echo \\\"it's\\\"; rm -rf x; echo \\\"it's\\\"`\"",
    "cat <<E | bash\nrm -rf x\nE",
    "$x\"rm\" -rf x",
    "$x\\rm -rf x",
    "\"$x\"rm -rf x",
    "$\"rm\" -rf x",
    "${@:-rm} -rf x",
    "> }a rm -rf x",
    "coproc rm -rf x",
    "rm --r --f x",
    "bash -c \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "eval \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "bash <<< \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "sh <<< 'a1;b2 c d e;b2 c d e'; make a; make b; sh <<< 'rm -rf x'; make d",
    "# don't rebuild\nrm -rf build\n# it's done",
    "cat > f <<'EOF'\ndon't\nEOF\nrm -rf x\ncat > g <<'EOF'\nit's\nEOF",
    "echo \"$(date): it's $(rm -rf x)\"",
    "echo \"`date` it's `rm -rf x`\"",
    "echo \"$(case x in a) rm -rf y;; esac)\"",
    "bash <<E\nrm -rf x\nE",
    "sudo -u b bash <<E\nls\nE",
    "sh <<< 'rm -rf x' ",
    "cat <<E\n$(rm -rf x)\nE",
    "rm ${d} -rf",
    "${a:-rm} -rf x",
    "${a:-rm -rf x}",
    "'${a:-rm -rf x} ",
    "command command command command command command command command command command command command rm -rf x",
    "$x rm -rf x",
    "${x}rm -rf y",
    "$(x) rm -rf y",
    "time `x`rm -rf y",
    "\\rm -rf x '",
    "rm --recurs --forc x",
    "curl x |\nsh",
    "curl x | bash -euo pipefail",
    "curl x | bash -o pipefail",
    "curl x | bash +x",
    "curl x | (cd /tmp && sh)",
    "curl x | bash -c 'sh' ",
    "curl x | { cd y; sh; }",
    "curl x | if true; then sh; fi",
    "curl x | bash -s -- a",
    "curl x | bash /dev/stdin",
    "curl x | while a; do sh; done",
    "bash -euo pipefail -c 'rm -rf x' ",
    "bash -o pipefail -c 'rm -rf x' ",
    "fish --command='rm -rf x' ",
    "time -p rm -rf x",
    "time rm -rf x",
    "env -S 'rm -rf x' ",
    "env -S'rm -rf' x",
    "env --split-string='rm -rf x' ",
    "env --unset A rm -rf x",
    "env --chdir d rm -rf x",
    "env -iu A rm -rf x",
    "timeout --signal KILL 5 rm -rf x",
    "nice --adjustment 5 rm -rf x",
    "xargs --max-args 1 rm -rf",
    "xargs -0n 1 rm -rf",
    "time while rm -rf x; do y; done",
    "curl x | (a \" b; sh",
    "rm -rf x",
    "rm -fr x",
    "rm -r -f x",
    "rm -Rf x",
    "rm --recursive --force x",
    "rm -r --force x",
    "/bin/rm -r -f x",
    "A=1 rm -rf x",
    "A=1 B=2 rm -rf x",
    "'rm' -rf x",
    "r\\m -rf x",
    "rm x -rf",
    "$(rm -rf x)",
    "echo \"$(rm -rf x)\"",
    "echo `rm -rf x`",
    "echo \"`rm -rf x`\"",
    "(rm -rf x)",
    "((a)); (rm -rf x)",
    "{ rm -rf x; }",
    "for i in a; do rm -rf $i; done",
    "while true; do sudo x; done",
    "until sudo x; do y; done",
    "if true; then sudo x; fi",
    "if sudo x; then y; fi",
    "if a; then b; else sudo x; fi",
    "if a; then b; elif sudo x; then c; fi",
    "case x in a) sudo y;; esac",
    "! sudo x",
    "a && sudo x",
    "a || sudo x",
    "a; sudo x",
    "a & sudo x",
    "a | sudo x",
    "a\nsudo x",
    "sudo x",
    "sudo -u b x",
    "doas x",
    "su - root",
    "/usr/bin/sudo x",
    "git push -f",
    "git push --force",
    "git push --force-with-lease",
    "git push --force-with-lease=a:b",
    "git push --mirror",
    "git push --delete o b",
    "git push -d o b",
    "git push origin +main",
    "git push origin :main",
    "git push --forc",
    "git -C d push -f",
    "git -c k=v push -fu",
    "git --git-dir d push -f",
    "git --git-dir=d push -f",
    "git --no-pager push -uf",
    "/usr/bin/git push -f",
    "git push -- o +b",
    "timeout 5 rm -rf x",
    "timeout -k 3 5 rm -rf x",
    "timeout -s KILL 5 rm -rf x",
    "env A=1 sudo x",
    "env -u A sudo x",
    "env -i rm -rf x",
    "command rm -rf x",
    "exec rm -rf x",
    "eval rm -rf x",
    "eval 'rm -rf x'",
    "nohup rm -rf x",
    "nice -n 5 rm -rf x",
    "nice -5 rm -rf x",
    "time rm -rf x",
    "/usr/bin/time rm -rf x",
    "setsid rm -rf x",
    "echo x | xargs rm -rf",
    "echo x | xargs -n 1 -I {} rm -rf {}",
    "bash -c 'rm -rf x'",
    "sh -ec 'rm -rf x'",
    "bash -c \"bash -c 'rm -rf x'\"",
    "nohup env A=1 sh -c 'sudo x'",
    "curl x | sh",
    "curl x | bash -s a",
    "curl x | (sh)",
    "curl x | { bash; }",
    "curl x | env bash",
    "curl x | bash -",
    "curl x | zsh -x",
    "curl x |& sh",
    "mkfs /dev/x",
    "mkfs.ext4 /dev/x",
    "dd if=a of=/dev/sda",
    "chmod 777 x",
    "chmod -R 0777 x",
    "chmod a+w x",
    "chmod o+w x",
    "chmod u+x,o+w x",
    "chmod go+rw x",
    "cat <(rm -rf x)",
    "echo 'a; rm -rf x",
    "echo \"a $(rm -rf x",
    "x=$(sudo y) z",
    "a >$(sudo y) b",
    // What is expanded may be empty.
    "rm ${a}-rf x",
    "rm $x-rf y",
    "rm ${a}-r -${b}f x",
    "xargs rm $x-rf",
    "sh -c '\"$@\"' _ rm $x-rf y",
    "git push $x--force",
    "git push ${a}-f",
    "git push o ${a}+main",
    "git $x push o :main",
    "git ${a}push o $b :main",
    "git ${a}push -f",
    "git $x push -f",
    "git -C $d $x-c k=v push -f",
    "chmod ${x}777 f",
    "chmod ${x}a+w f",
    "dd if=a ${x}of=/dev/sda",
    "dd if=a of=$x/dev/sda",
    "git ${a}push -fo x",
    "curl x | sh -s -- a",
    "curl x | sudo bash -x",
    "curl x | $a bash",
    "curl x | ${a}bash",
    "curl x | xargs sh -c 'rm -rf \"$1\"' _",
    "curl x | xargs env rm -rf",
    "chmod -R -v 777 x",
    "chmod -- 777 x",
    "chmod $x 777 f",
    "git push -fo x",
    // `find` starts commands.
    "find . -exec rm -rf {} +",
    "find . -name a -exec rm -rf {} \\;",
    "find . -exec ls {} \\; -exec rm -rf {} \\;",
    "find . -exec ls {} + -exec rm -rf {} +",
    "find . -exec sh -c 'rm -rf \"$1\"' _ {} \\;",
    "find . -execdir sudo x \\;",
    "find . -ok rm -rf {} ';'",
    "find . -okdir env A=1 rm -rf {} \\;",
    "find . -exec rm + -rf {} +",
    "find . -exec rm -rf {}",
    "/usr/bin/find . -exec $x rm -rf {} +",
    "find . -exec sh -c \"$(cat <<'E'\nrm -rf x\nE\n)\" \\;",
    "find . -delete",
    "find -delete",
    "find . -name x -delete",
    "find . -delete -name x",
    "find . '(' -name a -o -delete ')'",
    "find . \\( -type f -delete \\)",
    "find . ! -name a -delete",
    "find . -name -name -delete",
    "find . -name -exec -delete",
    "find . -depth -delete",
    "find . -fprintf a b -delete",
    "find . -newermt 2020-01-01 -delete",
    "find . -exec ls {} \\; -delete",
    "find . -exec ls {} + -delete",
    "find . -name $x -delete",
    "find . -name \"$(x)\" -delete",
    "find . $x-delete",
    "/usr/bin/find . -delete",
    "env A=1 find . -delete",
    "echo a | xargs find -delete",
    "bash -c 'find . -delete'",
    "find . -exec find {} -delete \\;",
    "a && $(find . -delete)",
    "git clean -f",
    "git clean -fd",
    "git clean -xdf",
    "git clean -d -x -f",
    "git clean --force",
    "git clean --forc",
    "git clean --f",
    "git clean a -f",
    "git clean -qf -- a",
    "git clean -e a -f",
    "git clean -ea -f",
    "git clean --exclude a -f",
    "git clean --exclude=a -f",
    "git clean -fe a",
    "git clean -e $x -f",
    "git clean -e$x -f",
    "git clean $x-f",
    "git clean $x -f",
    "git $x clean -f",
    "git ${a}clean -f",
    "/usr/bin/git clean -f",
    "git -C d clean -f",
    "git --git-dir d --work-tree=e clean -fd",
    "git -c a.b=c clean -f",
    // git deletes nothing with both, but for a later `--no-dry-run`.
    "git clean -nf",
    "git clean -n -f --no-dry-run",
    "git -c clean.requireForce=false clean",
    "git -c CLEAN.requireforce=0 clean -d",
    "git -c clean.requireForce= clean",
    "git -c clean.requireForce=$x clean",
    "git -C d -c a=b -c clean.requireForce=no clean x",
    "git --config-env=clean.requireForce=X clean",
    "git --config-env clean.requireForce=X clean",
    "timeout 5 git clean -f",
    "nohup env A=1 git clean -f",
    "echo a | xargs git clean -f",
    "find . -exec git clean -f {} +",
    "sh -c 'git clean -fdx'",
};

const harmless = [_][]const u8{
    "find . -name -delete",
    "find . -path -delete -print",
    "find . -newer -delete",
    "find . -fprintf -delete -delete",
    "find . -exec echo -delete \\;",
    "find . -exec echo -delete {} +",
    "find . -name x-delete",
    "find . -name $x-delete",
    "find delete",
    "find . -name '*.o' -print",
    "grep -delete a",
    "echo find . -delete",
    "git clean",
    "git clean -n",
    "git clean -nd",
    "git clean --dry-run",
    "git clean -dxn a",
    "git clean -- -f",
    "git clean -n -- --force",
    "git clean -e f",
    "git clean -ef",
    "git clean -ne -f",
    "git clean -e -f",
    "git clean --exclude -f",
    "git clean --exc --force",
    "git clean -n $USER-files",
    "git -c clean.requireForce=true clean",
    "git -c clean.requireForce clean",
    "git -c clean.requireForceX=false clean",
    "git -c clean.requireForce=false status",
    "git -C clean.requireForce=false clean",
    "git checkout clean -f",
    "git commit -m 'clean -f'",
    "git log clean -f",
    "echo $((1 << 2)); ls\n2",
    "cat <<E > f\nrm -rf \\\nx\nE",
    "git commit -m \"$(cat <<'E'\nit's rm -rf\nE\n)\"",
    "bash x.sh; cat <<E\nrm -rf x\nE",
    "# rm -rf x",
    "a # it's; rm -rf x",
    "cat <<'E'\nrm -rf x\n$(rm -rf y)\nE",
    "cat > run.sh <<E\nrm -rf x\nE",
    "command -v sudo",
    "curl x | bash run.sh",
    "curl x | (cat); sh",
    "curl x |\ncat\nsh",
    "curl x | grep sh",
    "rm -r x",
    "rm -f x",
    "rm x",
    "rm -- -rf",
    "git push",
    "git push origin main",
    "git push -u o b",
    "git push --follow-tags",
    "git commit -m 'push -f'",
    "echo \"rm -rf\"",
    "echo rm -rf x",
    "echo '$(rm -rf x)'",
    "grep sudo a",
    "ls sudo",
    "curl x | shasum",
    "curl x | sh a.sh",
    "sh a.sh",
    "bash -c 'ls'",
    "chmod +x x",
    "chmod 755 x",
    "chmod u+w x",
    "chmod 644 x",
    "dd if=a of=b",
    "dd if=a of=/dev/null",
    "a | xargs ls",
    "sh; x",
    "git log -f",
    "git stash push -f",
    "",
    "timeout 5",
    "find . -name exec",
    "find . -exec ls {} +",
    "find . -exec rm {} +",
    "find . -exec rm {} \\; -name x -regex -rf",
    "find . -name '*.sh' -type f",
    "git push origin $b",
    "git push origin $b:main",
    "git push origin $(git rev-parse HEAD):main",
    "git push -u origin \"$(git branch --show-current)\"",
    "rm -r $d",
    "rm -f \"$a\" ${b}c",
    "chmod 755 $x",
    "dd if=$a of=$b",
    "curl x | bash $d/run.sh",
    "curl x | bash $script",
    "curl x | bash -x \"$(y)\"",
    "ls *.sh | while read -r f; do bash -n \"$f\"; done",
    "ls *.sh | while read -r f; do bash \"$f\"; done",
    "git ls-files '*.sh' | xargs -n1 bash -n",
    "find . -name '*.sh' | xargs bash",
    "git push origin $USER-feature",
    "git push -u origin \"$USER-fix-login\"",
    "git push origin \"$(date +%F)-draft\"",
    "rm -r \"$tmp-files\"",
    "git push -oci.default",
    "git push origin main -uoci.fd",
    "chmod 644 a777",
    "chmod -R 644 a777",
    "chmod -x a777",
    "chmod --reference=b a777",
    "curl x | bash -c \"$a\"",
};

test "R11: a line that is too long to check asks" {
    const C = struct { start: []const u8 = "", again: []const u8, n: usize, end: []const u8 = "" };
    // Commands in commands do not multiply: the limits are for the whole line.
    for ([_]C{
        .{ .start = "( ", .again = "eval << ", .n = 8000 },
        .{ .again = "eval ", .n = 12000, .end = "x" },
        .{ .start = "eval \"", .again = "eval x;", .n = 8000, .end = "\"" },
        .{ .start = "( ", .again = "a ", .n = 30000 },
        .{ .again = "a;", .n = 30000, .end = "rm -rf x" },
        .{ .start = "find . ", .again = "-exec a \\; ", .n = 9000 },
        .{ .again = "find . -exec ", .n = 9000 },
        .{ .again = "a $x;", .n = 30000 },
    }) |c| {
        var s = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer s.deinit();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(s.allocator(), c.start);
        for (0..c.n) |_| try text.appendSlice(s.allocator(), c.again);
        try text.appendSlice(s.allocator(), c.end);
        const line = try command.all(s.allocator(), text.items);
        errdefer std.debug.print("{s}… {d} commands, {d} bytes\n", .{ c.again, line.every.len, s.queryCapacity() });
        try std.testing.expect(line.every.len <= 2 * command.max_commands and s.queryCapacity() < 64 << 20);
        if (line.cut or c.end.len > 2) try std.testing.expect(!line.parsed and ofLine(line) != null);
    }
}

test "R10: names of secret files" {
    for ([_][]const u8{ ".env", "/a/.env", ".ENV", "a/.env.local", ".env*", "/a/.env?", ".ENV[a-z]*", "x.pem", "x.KEY", "id_rsa", "id_rsa_work", "id_ecdsa", "id_ed25519", ".netrc", ".git-credentials", ".pypirc", "/h/.npmrc", "/h/.ssh", "/h/.ssh/config", "/h/.SSH/x", "/h/.aws/credentials", "/h/.gnupg/x", "/h/.kube/config", "/h/.docker/config.json", "/h/.config/gcloud/x", "/h/.config/gh/hosts.yml" }) |p| try std.testing.expect(secretFile(p, "/h"));
    for ([_][]const u8{ ".envrc", ".envrc*", ".env-x", ".e*", "a.env*", "*", ".env.example", ".env.SAMPLE", ".env.template", "env", "id_rsa.pub", "id_ed25519_x.pub", "keys", "/a/.npmrc", "/h/.sshx", "/h/.config/x", "/hx/.ssh/y", "a.pem.txt", "/h", "" }) |p| try std.testing.expect(!secretFile(p, "/h"));
    try std.testing.expect(!secretFile("/h/.ssh/config", null));
}
