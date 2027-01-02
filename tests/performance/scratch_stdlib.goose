import std;
import regex;
import json;
import csv;
import slice_pool;
import slot_pool;

fn run(
    text: const u8[:],
    json_in: const u8[:],
    csv_in: const u8[:],
    n: i64
) -> i64 {
    var total = 0;
    for i in n {
        var scratch: u8[>..] = [];
        format(scratch, i, ":", text);
        total += scratch.len;
    }
    for i in n {
        let re = regex::compile("[0-9]+");
        if regex::matches(re, text) { total += i; }
    }
    for i in n {
        var doc: json::Node[>..] = [];
        var dec: u8[>..] = [];
        let root, err = json::parse(json_in, doc, dec);
        if root && err.len == 0 { total += i; }
    }
    for i in n {
        let ok = csv::each_record(csv_in) { fields =>
            total += fields.len;
        };
        if ok { total += 1; }
    }
    var sp = slice_pool<u8> {};
    for i in n {
        let buf = alloc_slice(sp, 16);
        buf[0] = i as! u8;
        total += buf[0];
        free_slice(sp, buf);
    }
    var slp = slot_pool<i64> {};
    for i in n {
        let slot = alloc_index(slp, i);
        total += slp.items[slot];
        free(slp, slot);
    }
    return total;
}

fn main() {
    print(run("abc123", "{\"a\":1}", "1,2\n3,4", 4));
}
