# 公开的真人中文录音（FLEURS，CC BY 4.0）：取前 160 段转成 16kHz
import pyarrow.parquet as pq, soundfile as sf, io, sys, os, json
out = sys.argv[2]; os.makedirs(out, exist_ok=True); rows = []
f = pq.ParquetFile(sys.argv[1]); print(f.schema_arrow.names)
for b in f.iter_batches(batch_size=20, columns=['audio', 'transcription', 'raw_transcription']):
    for r in b.to_pylist():
        i = len(rows)
        if i >= 160: break
        x, sr = sf.read(io.BytesIO(r['audio']['bytes']), dtype='float32'); assert sr == 16000 and x.ndim == 1, (sr, x.shape)
        sf.write(f'{out}/{i}.wav', x, 16000, subtype='PCM_16')
        rows.append(r['raw_transcription'] or r['transcription'])
    if len(rows) >= 160: break
json.dump(rows, open(f'{out}/ref.json', 'w'), ensure_ascii=False); print(len(rows), rows[:2])
