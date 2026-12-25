package audio

/*
#include <opus/opus.h>
static OpusEncoder *fq_enc_new(int *err) { return opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, err); }
*/
import "C"

import (
	"errors"
	"math"
	"unsafe"
)

// encodeTone makes Opus packets of a 440 Hz tone (used by tests to build a real voice note).
func encodeTone(frames int) ([][]byte, error) {
	var cerr C.int
	enc := C.fq_enc_new(&cerr)
	if enc == nil {
		return nil, errors.New("encoder")
	}
	defer C.opus_encoder_destroy(enc)
	frame := make([]int16, 960)
	out := make([]byte, 4000)
	var packets [][]byte
	for f := 0; f < frames; f++ {
		for i := range frame {
			frame[i] = int16(8000 * math.Sin(2*math.Pi*440*float64(f*960+i)/48000))
		}
		n := C.opus_encode(enc, (*C.opus_int16)(unsafe.Pointer(&frame[0])), 960, (*C.uchar)(unsafe.Pointer(&out[0])), 4000)
		if n < 0 {
			return nil, errors.New("encode")
		}
		packets = append(packets, append([]byte(nil), out[:n]...))
	}
	return packets, nil
}
