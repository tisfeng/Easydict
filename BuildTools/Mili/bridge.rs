use mili_web::{bilingual::BilingualSentence, Mili};
use std::{
    ffi::{c_char, CStr},
    fs,
    panic::{catch_unwind, AssertUnwindSafe},
    path::Path,
    ptr,
};

const VOICES: [&str; 3] = ["suqing", "linxi", "luchuan"];

pub struct EDModel {
    // Field order matters. Drop the model before the immutable GGUF backing allocations.
    engine: Mili,
    _storage: Vec<Vec<u32>>,
}

pub struct EDReading {
    sentences: std::vec::IntoIter<BilingualSentence>,
    audio: Vec<f32>,
}

fn load(root: &Path) -> Option<EDModel> {
    let mut storage = Vec::new();
    let mut engine = Mili::new();
    engine
        .load_yomi_bytes(&fs::read(root.join("yomi.gguf")).ok()?)
        .ok()?;
    for name in std::iter::once("trunk").chain(VOICES) {
        let bytes = fs::read(root.join(format!("{name}.gguf"))).ok()?;
        let mut words = vec![0u32; bytes.len().div_ceil(4)];
        // The upstream reader requires 4-byte alignment and retains static slices.
        // Never resize, mutate or export these buffers after loading. The engine
        // cannot escape EDModel, including during partial initialization.
        let raw = words.as_mut_ptr().cast::<u8>();
        unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), raw, bytes.len()) };
        storage.push(words);
        let aligned = unsafe { std::slice::from_raw_parts(raw, bytes.len()) };
        if name == "trunk" {
            engine.load_trunk_static(aligned).ok()?;
        } else {
            engine.load_adapter_static(aligned).ok()?;
        }
    }
    Some(EDModel {
        engine,
        _storage: storage,
    })
}

#[no_mangle]
pub unsafe extern "C" fn ed_model_create(directory: *const c_char) -> *mut EDModel {
    if directory.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(|| load(Path::new(CStr::from_ptr(directory).to_str().ok()?)))
        .ok()
        .flatten()
        .map_or(ptr::null_mut(), |m| Box::into_raw(Box::new(m)))
}

#[no_mangle]
pub unsafe extern "C" fn ed_model_destroy(model: *mut EDModel) {
    if !model.is_null() {
        drop(Box::from_raw(model));
    }
}

#[no_mangle]
pub unsafe extern "C" fn ed_read(model: *const EDModel, text: *const c_char) -> *mut EDReading {
    if model.is_null() || text.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let input = CStr::from_ptr(text).to_str().ok()?;
        let sentences = (*model).engine.read_bilingual(input).into_iter();
        Some(Box::into_raw(Box::new(EDReading {
            sentences,
            audio: vec![],
        })))
    }))
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn ed_reading_destroy(reading: *mut EDReading) {
    if !reading.is_null() {
        drop(Box::from_raw(reading));
    }
}

#[no_mangle]
pub unsafe extern "C" fn ed_next_at_rate(
    model: *const EDModel,
    reading: *mut EDReading,
    voice: *const c_char,
    rate: f32,
    samples: *mut *const f32,
) -> isize {
    if samples.is_null() {
        return -1;
    }
    *samples = ptr::null();
    if model.is_null() || reading.is_null() || voice.is_null() {
        return -1;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let reading = &mut *reading;
        let Some(s) = reading.sentences.next() else {
            return 0;
        };
        let Some(index) = VOICES
            .iter()
            .position(|v| v.as_bytes() == CStr::from_ptr(voice).to_bytes())
        else {
            return -1;
        };
        let Ok(result) = (*model).engine.synthesize_with_adapter(
            &s.symbols,
            &s.tones,
            index,
            s.default_speed * rate,
            0.,
            0,
        ) else {
            return -1;
        };
        reading.audio = result.audio();
        if reading.audio.is_empty() {
            -1
        } else {
            *samples = reading.audio.as_ptr();
            reading.audio.len() as isize
        }
    }))
    .unwrap_or(-1)
}
