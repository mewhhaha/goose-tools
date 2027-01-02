import std;
import regex;
import json;
import csv;
import slice_pool;
import slot_pool;

fn make_buf(n: i64) -> u8[>..] {
    for i in n {
        var out: u8[>..] = [];
        out.push(i as! u8);
        return out;
    }
    return [];
}

fn make_buf_const_match(n: i64) -> u8[>..] {
    for i in n {
        var out: u8[>..] = [];
        out.push(i as! u8);
        match 1 {
            1 => {
                return out;
            },
            _ => {}
        }
    }
    return [];
}

fn make_buf_runtime_match(n: i64) -> u8[>..] {
    for i in n {
        var out: u8[>..] = [];
        out.push(i as! u8);
        match i {
            0 => {
                return out;
            },
            _ => {}
        }
    }
    return [];
}

fn run(
    patterns: const (const u8[:])[:],
    json_docs: const (const u8[:])[:],
    csv_docs: const (const u8[:])[:],
    text: const u8[:],
    n: i64
) -> i64 {
    var total = 0;
    var hoisted: u8[>..] = [];
    for i in n {
        hoisted.clear();
        format(hoisted, i, ":", text);
        total += hoisted.len;
    }
    for i in n {
        var empty: u8[>..] = [];
        empty.resize(0);
        total += empty.len + i;
    }
    // Unreachable growth inside constant-false branch must be ignored.
    for i in n {
        var dead_buf: u8[>..] = [];
        if false {
            dead_buf.push(i as! u8);
        }
        total += dead_buf.len;
    }
    let re_once = regex::compile("[0-9]+");
    for i in n {
        if regex::matches(re_once, text) { total += i; }
    }
    for pat in patterns {
        let re = regex::compile(pat);
        if regex::matches(re, text) { total += 1; }
    }
    // Effectful 2-arg regex::compile(pattern, err) appends diagnostics to err.
    var err_buf: u8[>..] = [];
    for i in n {
        let re_err = regex::compile("(", err_buf);
        if regex::matches(re_err, text) { total += 1; }
    }
    total += err_buf.len;
    for raw in json_docs {
        var doc: json::Node[>..] = [];
        var dec: u8[>..] = [];
        let root, err = json::parse(raw, doc, dec);
        if root && err.len == 0 { total += 1; }
    }
    for raw in csv_docs {
        let ok = csv::each_record(raw) { fields =>
            total += fields.len;
        };
        if ok { total += 1; }
    }
    var sp = slice_pool<u8> {};
    let kept_buf = alloc_slice(sp, 16);
    for i in n {
        kept_buf[0] = i as! u8;
        total += kept_buf[0];
    }
    free_slice(sp, kept_buf);
    for i in n {
        let dynamic_buf = alloc_slice(sp, i + 1);
        dynamic_buf[0] = i as! u8;
        total += dynamic_buf[0];
        free_slice(sp, dynamic_buf);
    }
    // Reads default-initialized zero state before writing: hoisting without reset changes output.
    for i in n {
        let zeroed = alloc_slice(sp, 8);
        zeroed[0] += 1;
        total += zeroed[0];
        free_slice(sp, zeroed);
    }
    // Size mutated via mutable reference alias is not loop-invariant.
    var sz = 4;
    let sz_alias .= sz;
    for i in n {
        sz_alias += 1;
        let grown_buf = alloc_slice(sp, sz);
        grown_buf[0] = i as! u8;
        total += grown_buf[0];
        free_slice(sp, grown_buf);
    }
    var slp = slot_pool<i64> {};
    var kept_slots: i64[>..] = [];
    for i in n {
        let slot = alloc_index(slp, i);
        kept_slots.push(slot);
    }
    // Early continue retains slot and bypasses free: not per-iteration churn.
    for i in n {
        let slot = alloc_index(slp, i);
        if i % 2 == 0 {
            kept_slots.push(slot);
            continue;
        }
        free(slp, slot);
    }
    for s in kept_slots {
        if s >= 0 && s < slp.items.len {
            total += slp.items[s];
        }
        free(slp, s);
    }
    for i in 1 {
        let re = regex::compile("[a-z]+");
        if regex::matches(re, text) { total += 1; }
    }
    total += make_buf(n).len +
        make_buf_const_match(n).len +
        make_buf_runtime_match(n).len;
    return total;
}

fn main() {
    let pats: (const u8[:])[2] = ["[0-9]+", "[a-z]+"];
    let jsons: (const u8[:])[2] = ["{\"a\":1}", "{\"b\":2}"];
    let csvs: (const u8[:])[2] = ["1,2", "3,4"];
    print(run(pats, jsons, csvs, "abc123", 3));
}
