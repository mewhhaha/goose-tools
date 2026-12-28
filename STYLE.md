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
vertical. Use one on a list likely to grow, where Goose permits it. Adding an argument then
costs one line. Without a trailing comma, the old last line has to change too. The formatter
preserves punctuation.

Split signatures at six parameters, other lists at nine entries. Aim for 100 columns. A wider
list breaks at its commas. A group of 16 columns or less can overrun the target to avoid
stranding a short argument at the end of a long expression. A single argument can wrap a
multiline record without another level of indentation. Indent continuations by four spaces,
independent of the name before them.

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

## Keep numeric tables readable

Eight or more plain numeric literals form rows of up to eight values. Keep existing row
breaks, so changing one row does not reflow the rest. Comments, operators and nested
expressions use ordinary list layout.

Before

```goose
const ORDER: u8[12] = [3,0,1,2,7,4,5,6,11,8,9,10];
```

After

```goose
const ORDER: u8[12] = [
    3, 0, 1, 2, 7, 4, 5, 6,
    11, 8, 9, 10
];
```

## Make control flow visible

Expand function bodies and blocks with multiple statements. Keep empty blocks compact.
A branch or loop with one action can stay inline when its body fits in 36 columns including
braces. Break long boolean chains after the operators so a
reviewer can compare clauses line by line. Keep one blank line between logical sections. Contiguous
`extern fn` imports stay together so adding a host symbol costs one line.

A chain with at least four logical operators or more than 88 columns breaks after its operators.
Count each group independently. A comma in a nested call belongs to the call, and a short alternative
inside parentheses stays together.

Before

```goose
if allowed(a,b) && (cached || warm) && visible(x,y) && ready && connected {return;}
```

After

```goose
if allowed(a, b) &&
    (cached || warm) &&
    visible(x, y) &&
    ready &&
    connected { return; }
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
