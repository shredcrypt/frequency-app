// Package audio converts WhatsApp voice notes (Ogg Opus, which macOS can't play) into a small
// 16 kHz mono WAV, once, when you first play them. Nothing stays decoded in memory.
package audio

/*
#include <opus/opus.h>
#include <stdlib.h>

static OpusDecoder *fq_dec_new(int rate, int ch, int *err) { return opus_decoder_create(rate, ch, err); }
static int fq_decode(OpusDecoder *d, const unsigned char *p, int n, opus_int16 *pcm, int frame) {
	return opus_decode(d, p, n, pcm, frame, 0);
}
*/
import "C"

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"unsafe"
)

const outRate = 16000 // speech quality; ~1.9 MB per minute

// OggOpusToWAV decodes an Ogg Opus file to 16-bit mono PCM WAV.
func OggOpusToWAV(ogg []byte) ([]byte, error) {
	packets, err := oggPackets(ogg)
	if err != nil {
		return nil, err
	}
	if len(packets) < 2 || !bytes.HasPrefix(packets[0], []byte("OpusHead")) || len(packets[0]) < 19 {
		return nil, errors.New("not an Opus voice note")
	}
	channels := int(packets[0][9])
	if channels < 1 || channels > 2 {
		return nil, fmt.Errorf("unsupported channel count %d", channels)
	}
	preSkip := int(binary.LittleEndian.Uint16(packets[0][10:12])) * outRate / 48000

	var cerr C.int
	dec := C.fq_dec_new(outRate, C.int(channels), &cerr)
	if cerr != C.OPUS_OK || dec == nil {
		return nil, fmt.Errorf("opus decoder: %d", int(cerr))
	}
	defer C.opus_decoder_destroy(dec)

	const maxFrame = outRate * 120 / 1000 // 120 ms
	buf := make([]int16, maxFrame*channels)
	pcm := make([]int16, 0, len(ogg)*8)
	for _, p := range packets[2:] { // skip OpusHead, OpusTags
		if len(p) == 0 {
			continue
		}
		n := C.fq_decode(dec, (*C.uchar)(unsafe.Pointer(&p[0])), C.int(len(p)), (*C.opus_int16)(unsafe.Pointer(&buf[0])), maxFrame)
		if n < 0 {
			continue // skip a corrupt packet instead of failing the whole note
		}
		for i := 0; i < int(n); i++ {
			if channels == 2 {
				pcm = append(pcm, int16((int32(buf[2*i])+int32(buf[2*i+1]))/2))
			} else {
				pcm = append(pcm, buf[i])
			}
		}
	}
	if preSkip < len(pcm) {
		pcm = pcm[preSkip:]
	}
	return wav(pcm), nil
}

// oggPackets reassembles the logical packets of a single-stream Ogg file.
func oggPackets(b []byte) ([][]byte, error) {
	var packets [][]byte
	var cur []byte
	for off := 0; off < len(b); {
		if off+27 > len(b) || string(b[off:off+4]) != "OggS" {
			if len(packets) == 0 {
				return nil, errors.New("not an Ogg file")
			}
			break
		}
		nseg := int(b[off+26])
		segTable := off + 27
		data := segTable + nseg
		if data > len(b) {
			break
		}
		pos := data
		for i := 0; i < nseg; i++ {
			l := int(b[segTable+i])
			if pos+l > len(b) {
				return packets, nil
			}
			cur = append(cur, b[pos:pos+l]...)
			pos += l
			if l < 255 { // packet ends here
				packets = append(packets, cur)
				cur = nil
			}
		}
		off = pos
	}
	return packets, nil
}

func wav(pcm []int16) []byte {
	var w bytes.Buffer
	dataLen := uint32(len(pcm) * 2)
	w.WriteString("RIFF")
	binary.Write(&w, binary.LittleEndian, 36+dataLen)
	w.WriteString("WAVEfmt ")
	binary.Write(&w, binary.LittleEndian, uint32(16))
	binary.Write(&w, binary.LittleEndian, uint16(1)) // PCM
	binary.Write(&w, binary.LittleEndian, uint16(1)) // mono
	binary.Write(&w, binary.LittleEndian, uint32(outRate))
	binary.Write(&w, binary.LittleEndian, uint32(outRate*2))
	binary.Write(&w, binary.LittleEndian, uint16(2))
	binary.Write(&w, binary.LittleEndian, uint16(16))
	w.WriteString("data")
	binary.Write(&w, binary.LittleEndian, dataLen)
	binary.Write(&w, binary.LittleEndian, pcm)
	return w.Bytes()
}
