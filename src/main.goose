import os;
import fmt;
import reduce_syntax;
import version;
import lsp.main;

const USAGE: const u8[:] = """
    usage: goose-tools fmt [--check | --diff | --verify] [path...]
           goose-tools lint [[--json | --sarif] [--no-fixes] | --diff] [--advice] [--explain-skipped] [--performance-only] [--stdlib dir] entry.goose
           goose-tools lint [--json] (--list-rules | --explain RULE)
           goose-tools expand [--kind all|const|generic|coro] [--filter NAME] [--include-stdlib] [--no-format] [--json] [--stdlib dir] ENTRY.goose
           goose-tools audit [--include-stdlib] [--fail-on KIND]... [--json] [--stdlib dir] ENTRY.goose
           goose-tools verify-gain [options] TRUSTED.goose
           goose-tools verify-gain --compare-file BEFORE.goose AFTER.goose [options]
           goose-tools inspect [--ir] [--wasm] [--asm] [--fn NAME] [--opt -O0|-O2] [--diff-opt | --diff OTHER.goose] [--goosew-flag FLAG]... [--json] entry.goose
           goose-tools bloat [--opt -O0|-O2] [--top N] [--group-by fn|file|origin|section] [--wasm-only] [--goosew-flag FLAG]... [--json] entry.goose
           goose-tools regions [--input FILE]... [--args "..."] [--opt -O0|-O2] [--headroom PCT] [--compare-modes] [--write-profile FILE] [--json] TRUSTED.goose
           goose-tools compile-profile [--opt -O0|-O2] [--cache-dir DIR] [--explain-cache] [--check-warm] [--compare-edit FILE=MODIFIED_FILE | --snapshot-before FILE] [--top N] [--rounds N] [--json] ENTRY.goose
           goose-tools reduce (--cmd SHELL | --crash [--match REGEX] | --diff-opt | --diff-compiler GOOSEW_A GOOSEW_B) [options] entry.goose
           goose-tools syntax-spans [file | -]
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
    if command == "syntax-spans" {
        return reduce_syntax_main(a[2..]);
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
