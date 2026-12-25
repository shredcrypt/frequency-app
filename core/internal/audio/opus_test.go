package audio

import (
	"bytes"
	"encoding/binary"
	"testing"
)

// Build a real Ogg Opus voice note (1 s of 440 Hz), then convert it.
func TestVoiceNoteRoundTrip(t *testing.T) {
	head := append([]byte("OpusHead"), 1, 1, 0x38, 0x01, 0x80, 0xBB, 0, 0, 0, 0, 0) // v1, mono, preskip 312, 48 kHz
	tone, err := encodeTone(50) // 50 × 20 ms = 1 s
	if err != nil {
		t.Fatal(err)
	}
	packets := append([][]byte{head, []byte("OpusTags\x00\x00\x00\x00\x00\x00\x00\x00")}, tone...)
	wavData, err := OggOpusToWAV(oggWrap(packets))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix(wavData, []byte("RIFF")) {
		t.Fatal("not a WAV")
	}
	samples := (len(wavData) - 44) / 2
	if samples < outRate*9/10 || samples > outRate*11/10 {
		t.Fatalf("got %d samples, want ~%d (1 s)", samples, outRate)
	}
}

// oggWrap puts each packet on its own page (enough for the parser; CRC isn't checked).
func oggWrap(packets [][]byte) []byte {
	var b bytes.Buffer
	for i, p := range packets {
		var segs []byte
		n := len(p)
		for n >= 255 {
			segs = append(segs, 255)
			n -= 255
		}
		segs = append(segs, byte(n))
		b.WriteString("OggS")
		b.WriteByte(0)
		b.WriteByte(0)
		binary.Write(&b, binary.LittleEndian, uint64(i))
		binary.Write(&b, binary.LittleEndian, uint32(1))
		binary.Write(&b, binary.LittleEndian, uint32(i))
		binary.Write(&b, binary.LittleEndian, uint32(0))
		b.WriteByte(byte(len(segs)))
		b.Write(segs)
		b.Write(p)
	}
	return b.Bytes()
}
