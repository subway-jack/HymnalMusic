Upstream: jianfch/stable-ts, release 2.19.1, MIT.
Source archive SHA-256: 0ecaf1ed93e029839569618d2da9a57b883ad04db21f0680146e0650caaf4f52

The imports of torchaudio in audio/utils.py, audio/output.py, and
non_whisper/transcribe.py are optional in this copy. HymnalMusic decodes local
audio with FFmpeg through whisper.load_audio into mono 16 kHz arrays before
alignment. No torchaudio resampling, filtering, or exporting is used.

The optional torchaudio operations raise a clear runtime error if explicitly
requested without the dependency. Alignment logic is unchanged.
