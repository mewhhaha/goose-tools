# Goose style for review

Run `bin/goose-tools fmt src` to rewrite a tree, or `bin/goose-tools fmt --check src` to list differences.
Use `bin/goose-tools fmt --diff src` to inspect a unified patch without editing the files.
The CLI, editor and delegated `goosew fmt` use one layout. There are no style settings.

## Keep the diff local

Give each statement, field and match arm its own line. Keep alternatives for one arm together.
Use four spaces per level and one space around assignments. Never pad adjacent declarations or
trailing comments into columns. A longer field name should change just its own line.

Before

```goose
struct Point{x:i64,y:i64,}
fn pick(n:i64,p:Point)->i64{let v=match n{1,2=>p.x,_=>p.y};return v;}
```

After

```goose
struct Point {
    x: i64,
    y: i64,
}

fn pick(n: i64, p: Point) -> i64 {
    let v = match n {
        1, 2 => p.x,
        _ => p.y
    };
    return v;
}
```

## Let lists grow downwards

A list that already spans lines stays expanded as it shrinks. A trailing comma also keeps a list
vertical. Add one when authoring a list that is likely to grow, where Goose permits it. The formatter
preserves punctuation, so an append to such a list is a one-line change.

Split signatures and arrays at three entries, calls at four, and record constructors at two.
Break shorter lists when the closing delimiter would pass column 88. This is a soft target. A
single argument can wrap a multiline record without another level of indentation. Indent wrapped
expressions by four spaces, independent of the width of the name before them.

Before

```goose
fn draw(x:i64,y:i64,z:i64,){let xyz=[x,y,z,];plot(xyz,1);}
```

After

```goose
fn draw(
    x: i64,
    y: i64,
    z: i64,
) {
    let xyz = [
        x,
        y,
        z,
    ];
    plot(xyz, 1);
}
```

## Make control flow visible

Expand function and loop bodies. Keep empty blocks compact. A short single-value branch or early
exit such as `if done { return; }` can stay inline. Break long boolean chains after the operators so a
reviewer can compare clauses line by line. Keep one blank line between logical sections. Contiguous
`extern fn` imports stay together so adding a host symbol costs one line.

A chain with at least three logical operators or more than 72 columns breaks after its operators.
Count each group independently. A comma in a nested call belongs to the call, and a short alternative
inside parentheses stays together.

Before

```goose
if allowed(a,b) && (cached || warm) && visible(x,y) && ready {return;}
```

After

```goose
if allowed(a, b) &&
    (cached || warm) &&
    visible(x, y) &&
    ready { return; }
```

After BOM removal and CRLF normalization, the renderer changes whitespace between tokens and comments
only. It reparses, compares exact token bytes, parser roles, closing brackets, comment bytes and comment
positions, then verifies a second render. A failed check leaves that file unchanged. Use `--check`
in CI to fail on invalid syntax. Directory `--verify` reports and skips unparseable files.

## Source that observes itself

The formatter refuses a layout that moves tokens in a document containing `src_line()`. A default
argument can observe the caller’s line. When formatting multiple paths together, the CLI checks
supplied files for such defaults and protects matching names in the other inputs. It also checks
for `embed_file` calls that could read Goose source, including literal paths to another input.
Computed paths can conservatively block the set. The diagnostic explains the refusal and the
affected file stays unchanged. `--verify` treats a refusal as an error.

These are syntax checks. The formatter does not resolve imports or inspect callers outside the
input set. The editor and standard input see one document. Keep generated or externally observed
source out of a formatting run. Source locations in traps and debugger traces can move.
