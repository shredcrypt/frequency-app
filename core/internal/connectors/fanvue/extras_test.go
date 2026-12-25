package fanvue

import (
	"encoding/json"
	"testing"
)

// Fanvue documents money and sizes as "number": decimals must decode, not fail the whole reply.
func TestDecimalNumbersDecode(t *testing.T) {
	var v struct {
		Variants []variant `json:"variants"`
	}
	if err := json.Unmarshal([]byte(`{"variants":[{"variantType":"thumbnail","url":"u","width":320.5,"height":240,"lengthMs":45000.7}]}`), &v); err != nil {
		t.Fatal(err)
	}
	if pick(v.Variants, "thumbnail") == nil || lengthOf(v.Variants) != 45000 {
		t.Fatalf("got %+v", v)
	}
	if cents(1394.6) != 1395 {
		t.Fatal("rounding")
	}
}
