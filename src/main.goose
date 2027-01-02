import os;
import fmt;
import version;
import lsp.main;

const USAGE: const u8[:] = """
    usage: goose-tools fmt [--check | --diff | --verify] [path...]
           goose-tools lint [[--json | --sarif] [--no-fixes] | --diff] [--advice] [--explain-skipped] [--performance-only] [--stdlib dir] entry.goose
           goose-tools lint [--json] (--list-rules | --explain RULE)
           goose-tools expand [--kind all|const|generic|coro] [--filter NAME] [--include-stdlib] [--no-format] [--json] [--stdlib dir] ENTRY.goose
           goose-tools audit [--include-stdlib] [--fail-on KIND]... [--json] [--stdlib dir] ENTRY.goose
           goose-tools verify-gain [--json | --diff] [--rounds N] [--input FILE]... TRUSTED.goose
           goose-tools lsp [--stdlib dir]
           goose-tools debug MODULE.wasm --input N [commands...]
           goose-tools --version

    Run goose-tools <command> --help for a command's options.

    """;

fn tools_main() -> i64 {
    let a = args();
    if a.len < 2 {
        write_stderr(USAGE);
        return 2;
    }
    let command = a[1];
    if command == "fmt" || command == "format" {
        return fmt_main(a[2..]);
    }
    if command == "lsp" {
        return checker_main(a[2..], MODE_LSP);
    }
    if command == "lint" {
        return checker_main(a[2..], MODE_LINT);
    }
    if command == "expand" {
        return checker_main(a[2..], MODE_EXPAND);
    }
    if command == "audit" {
        return checker_main(a[2..], MODE_AUDIT);
    }
    if command == "--version" {
        write_stdout("goose-tools ");
        write_stdout(VERSION);
        write_stdout("\n");
        return 0;
    }
    if command == "--help" || command == "help" {
        write_stdout(USAGE);
        return 0;
    }
    write_stderr("goose-tools: unknown command ");
    write_stderr(command);
    write_stderr("\n");
    write_stderr(USAGE);
    return 2;
}

fn main() {
    let code = tools_main();
    flush_stdout();
    if code != 0 {
        exit(code);
    }
}
