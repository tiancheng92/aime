//! Standalone native reference for the "nihaao" bridge measurement.
//! Excludes the C boundary, hit unpacking, ranking, loading and index construction.
#[path = "../../Engine/AimeCore/src/typo.rs"]
mod typo;
use std::{env, fs, hint::black_box, time::Instant};

fn main() {
    let tsv = fs::read_to_string(env::args().nth(1).expect("expected typo-words.tsv")).unwrap();
    let codes = tsv
        .lines()
        .map(|row| row.split_once('\t').unwrap().0)
        .collect::<Vec<_>>()
        .join("\n");
    let index = typo::Index::parse(codes.as_bytes()).unwrap();
    let input = b"nihaao";
    assert!(typo::SEGMENT.contains(&input.len()));
    let mut reference = Vec::new();
    index.probe(input, false, |word, weight| {
        let (bytes, len) = typo::unpack(word);
        reference.push((bytes[..len as usize].to_vec(), weight));
    });
    assert!(reference.len() <= typo::MAX_HITS);
    assert!(reference.iter().any(|(code, _)| code == b"nihao"));
    for _ in 0..10 {
        let start = Instant::now();
        let mut count = 0;
        for _ in 0..3000 {
            index.probe(black_box(input), false, |word, weight| {
                black_box((word, weight));
                count += 1;
            });
        }
        let elapsed = start.elapsed();
        assert_eq!(count, reference.len() * 3000);
        println!("{}", elapsed.as_nanos() as f64 / 3000.0);
    }
}
