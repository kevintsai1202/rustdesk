// 內建 AI 麥克風收音模組：透過 RustDesk 既有 cpal（Windows WASAPI / macOS CoreAudio 共享模式）直接錄製單聲道 WAV
use std::{
    sync::{mpsc, Arc, Mutex},
    thread::{self, JoinHandle},
};

use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    SampleFormat,
};
use hbb_common::{base64, log};

/// 單次進行中的錄音執行緒控制狀態
struct ActiveRecording {
    stop_tx: mpsc::Sender<()>,
    join_handle: JoinHandle<Result<(u32, Vec<i16>), String>>,
}

lazy_static::lazy_static! {
    /// 全域唯一進行中的 AI 語音錄音工作
    static ref ACTIVE_REC: Mutex<Option<ActiveRecording>> = Mutex::new(None);
}

/// 開始錄製本機預設麥克風；成功回傳空字串，失敗回傳錯誤訊息
pub fn start() -> String {
    let mut guard = ACTIVE_REC.lock().unwrap();
    if guard.is_some() {
        return "Voice recording is already in progress.".to_owned();
    }

    let (ready_tx, ready_rx) = mpsc::channel::<Result<(), String>>();
    let (stop_tx, stop_rx) = mpsc::channel::<()>();

    let handle = thread::spawn(move || capture_thread(ready_tx, stop_rx));
    match ready_rx.recv() {
        Ok(Ok(())) => {
            *guard = Some(ActiveRecording {
                stop_tx,
                join_handle: handle,
            });
            String::new()
        }
        Ok(Err(err)) => {
            let _ = handle.join();
            err
        }
        Err(_) => {
            let _ = handle.join();
            "Audio capture thread exited unexpectedly.".to_owned()
        }
    }
}

/// 停止錄音並回傳 `OK:<base64_wav>`，或 `ERR:<錯誤訊息>`
pub fn stop() -> String {
    let active = {
        let mut guard = ACTIVE_REC.lock().unwrap();
        guard.take()
    };
    let Some(rec) = active else {
        return "ERR:Voice recording is not active.".to_owned();
    };
    let _ = rec.stop_tx.send(());
    match rec.join_handle.join() {
        Ok(Ok((sample_rate, samples))) => {
            if samples.is_empty() {
                return "ERR:No audio captured from microphone.".to_owned();
            }
            let wav = encode_pcm16_mono_wav(&samples, sample_rate);
            format!("OK:{}", base64::encode(wav))
        }
        Ok(Err(err)) => format!("ERR:{err}"),
        Err(_) => "ERR:Audio capture thread panicked.".to_owned(),
    }
}

/// 取消進行中的錄音並釋放音訊裝置
pub fn cancel() {
    let active = {
        let mut guard = ACTIVE_REC.lock().unwrap();
        guard.take()
    };
    if let Some(rec) = active {
        let _ = rec.stop_tx.send(());
        let _ = rec.join_handle.join();
    }
}

/// 專屬音訊擷取執行緒（持有 `!Send` 的 `cpal::Stream`，直到收到停止訊號）
fn capture_thread(
    ready_tx: mpsc::Sender<Result<(), String>>,
    stop_rx: mpsc::Receiver<()>,
) -> Result<(u32, Vec<i16>), String> {
    let host = cpal::default_host();
    let Some(device) = host.default_input_device() else {
        let msg = "No default microphone found.".to_owned();
        let _ = ready_tx.send(Err(msg.clone()));
        return Err(msg);
    };
    let supported = match device.default_input_config() {
        Ok(cfg) => cfg,
        Err(err) => {
            let msg = format!("Failed to query microphone config: {err}");
            let _ = ready_tx.send(Err(msg.clone()));
            return Err(msg);
        }
    };

    let sample_rate = supported.sample_rate().0;
    let channels = supported.channels().max(1) as usize;
    let sample_format = supported.sample_format();
    let config: cpal::StreamConfig = supported.into();
    let max_samples = (sample_rate as usize).saturating_mul(60); // 單次最長 60 秒
    let samples = Arc::new(Mutex::new(Vec::<i16>::new()));
    let samples_cb = Arc::clone(&samples);

    let err_fn = |err: cpal::StreamError| {
        log::warn!("AI voice input stream error: {err}");
    };

    let stream_res = match sample_format {
        SampleFormat::F32 => device.build_input_stream(
            &config,
            move |data: &[f32], _| {
                push_mono_f32(&samples_cb, data, channels, max_samples);
            },
            err_fn,
            None,
        ),
        SampleFormat::I16 => device.build_input_stream(
            &config,
            move |data: &[i16], _| {
                push_mono_i16(&samples_cb, data, channels, max_samples);
            },
            err_fn,
            None,
        ),
        SampleFormat::U16 => device.build_input_stream(
            &config,
            move |data: &[u16], _| {
                push_mono_u16(&samples_cb, data, channels, max_samples);
            },
            err_fn,
            None,
        ),
        other => {
            let msg = format!("Unsupported microphone sample format: {other:?}");
            let _ = ready_tx.send(Err(msg.clone()));
            return Err(msg);
        }
    };

    let stream = match stream_res {
        Ok(s) => s,
        Err(err) => {
            let msg = format!("Failed to open microphone stream: {err}");
            let _ = ready_tx.send(Err(msg.clone()));
            return Err(msg);
        }
    };

    if let Err(err) = stream.play() {
        let msg = format!("Failed to start microphone stream: {err}");
        let _ = ready_tx.send(Err(msg.clone()));
        return Err(msg);
    }

    let _ = ready_tx.send(Ok(()));
    let _ = stop_rx.recv();
    drop(stream);

    let mut out = samples.lock().unwrap();
    Ok((sample_rate, std::mem::take(&mut *out)))
}

/// 將多聲道 f32 樣本混音為單聲道 i16 並寫入緩衝區
fn push_mono_f32(buf: &Mutex<Vec<i16>>, data: &[f32], channels: usize, max_samples: usize) {
    let mut guard = buf.lock().unwrap();
    for frame in data.chunks(channels) {
        if guard.len() >= max_samples {
            break;
        }
        let sum: f32 = frame.iter().copied().sum();
        let avg = (sum / frame.len() as f32).clamp(-1.0, 1.0);
        guard.push((avg * i16::MAX as f32) as i16);
    }
}

/// 將多聲道 i16 樣本混音為單聲道 i16 並寫入緩衝區
fn push_mono_i16(buf: &Mutex<Vec<i16>>, data: &[i16], channels: usize, max_samples: usize) {
    let mut guard = buf.lock().unwrap();
    for frame in data.chunks(channels) {
        if guard.len() >= max_samples {
            break;
        }
        let sum: i32 = frame.iter().map(|&v| v as i32).sum();
        guard.push((sum / frame.len() as i32) as i16);
    }
}

/// 將多聲道 u16 樣本混音為單聲道 i16 並寫入緩衝區
fn push_mono_u16(buf: &Mutex<Vec<i16>>, data: &[u16], channels: usize, max_samples: usize) {
    let mut guard = buf.lock().unwrap();
    for frame in data.chunks(channels) {
        if guard.len() >= max_samples {
            break;
        }
        let sum: i32 = frame.iter().map(|&v| v as i32 - 32768).sum();
        guard.push((sum / frame.len() as i32).clamp(i16::MIN as i32, i16::MAX as i32) as i16);
    }
}

/// 將 16-bit 單聲道 PCM 樣本封裝成標準 RIFF/WAVE 位元組
pub(crate) fn encode_pcm16_mono_wav(samples: &[i16], sample_rate: u32) -> Vec<u8> {
    let data_len = (samples.len() * 2) as u32;
    let byte_rate = sample_rate.saturating_mul(2);
    let mut out = Vec::with_capacity(44 + data_len as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36u32.saturating_add(data_len)).to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // Mono
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&byte_rate.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes()); // BlockAlign
    out.extend_from_slice(&16u16.to_le_bytes()); // BitsPerSample
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wav_header_is_valid() {
        let wav = encode_pcm16_mono_wav(&[0, 1000, -1000, 32767], 48000);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(&wav[36..40], b"data");
        assert_eq!(wav.len(), 44 + 8);
    }
}
