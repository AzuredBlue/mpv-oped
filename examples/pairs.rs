// research: list shared runs between neighbouring .fp files (raw u32 le)
use oped::{chroma::{ITEM, CONTEXT, SAMPLE_RATE}, matcher};
fn load(p: &str) -> Vec<u32> { std::fs::read(p).unwrap().chunks_exact(4).map(|c| u32::from_le_bytes(c.try_into().unwrap())).collect() }
fn main() {
    let ctr = CONTEXT as f64 / SAMPLE_RATE as f64 / 2.0;
    let f: Vec<String> = std::env::args().skip(1).collect();
    let v: Vec<_> = f.iter().map(|p| load(p)).collect();
    let mut t = std::time::Duration::ZERO;
    for i in 0..v.len() { for j in i+1..(i+3).min(v.len()) {
        let s = std::time::Instant::now();
        let r = matcher::runs(&v[i], &v[j], 0);
        t += s.elapsed();
        for r in r { println!("{i}\t{j}\t{:.2}\t{:.2}\t{:.2}\t{:.2}", r.a_start as f64*ITEM+ctr, r.a_end() as f64*ITEM+ctr, r.b_start as f64*ITEM+ctr, r.error); }
    }}
    eprintln!("{:?}", t);
}
