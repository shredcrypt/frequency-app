// Package ipc is a tiny bidirectional JSON-lines RPC used over inherited pipes
// (app ⇄ core over the core's stdin/stdout, core ⇄ iMessage agent over the agent's stdin/stdout).
// There is no listening socket at all, so no other process can connect.
package ipc

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
)

type frame struct {
	ID     int64           `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Params json.RawMessage `json:"params,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
	Event  string          `json:"event,omitempty"`
	Data   json.RawMessage `json:"data,omitempty"`
}

type outFrame struct {
	ID     int64  `json:"id,omitempty"`
	Method string `json:"method,omitempty"`
	Params any    `json:"params,omitempty"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
	Event  string `json:"event,omitempty"`
	Data   any    `json:"data,omitempty"`
}

var bufPool = sync.Pool{
	New: func() any { return bytes.NewBuffer(make([]byte, 0, 512)) },
}

type Handler func(method string, params json.RawMessage) (any, error)
type EventHandler func(event string, data json.RawMessage)

type Peer struct {
	r           *bufio.Reader
	w           io.Writer
	wmu         sync.Mutex
	nextID      atomic.Int64
	pmu         sync.Mutex
	pending     map[int64]chan frame
	peakPending int
	closed      chan struct{}
	once        sync.Once
}

func NewPeer(r io.Reader, w io.Writer) *Peer {
	return &Peer{
		r:       bufio.NewReaderSize(r, 64<<10),
		w:       w,
		pending: map[int64]chan frame{},
		closed:  make(chan struct{}),
	}
}

// ReadLine reads one raw line before the RPC loop starts (used for the key handshake).
func (p *Peer) ReadLine() ([]byte, error) {
	line, err := p.r.ReadBytes('\n')
	if len(line) > 0 && line[len(line)-1] == '\n' {
		line = line[:len(line)-1]
	}
	return line, err
}

// Run reads frames until EOF. Requests are dispatched to h on their own goroutine.
func (p *Peer) Run(h Handler, ev EventHandler) error {
	defer p.close()
	for {
		line, err := p.r.ReadSlice('\n')
		if errors.Is(err, bufio.ErrBufferFull) {
			head := append([]byte(nil), line...)
			rest, rerr := p.r.ReadBytes('\n')
			buf := make([]byte, len(head)+len(rest))
			copy(buf, head)
			copy(buf[len(head):], rest)
			line = buf
			err = rerr
		}
		if len(line) > 1 {
			var f frame
			if jerr := json.Unmarshal(line, &f); jerr == nil {
				p.dispatch(f, h, ev)
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

func (p *Peer) dispatch(f frame, h Handler, ev EventHandler) {
	switch {
	case f.Method != "":
		go func() {
			var res any
			var err error
			if h == nil {
				err = fmt.Errorf("no handler")
			} else {
				res, err = h(f.Method, f.Params)
			}
			if err != nil {
				_ = p.writeValue(outFrame{ID: f.ID, Error: err.Error()})
				return
			}
			if werr := p.writeValue(outFrame{ID: f.ID, Result: res}); werr != nil {
				_ = p.writeValue(outFrame{ID: f.ID, Error: werr.Error()})
			}
		}()
	case f.Event != "":
		if ev != nil {
			ev(f.Event, f.Data)
		}
	case f.ID != 0:
		p.pmu.Lock()
		ch := p.pending[f.ID]
		p.deletePendingLocked(f.ID)
		p.pmu.Unlock()
		if ch != nil {
			ch <- f
		}
	}
}

func (p *Peer) deletePendingLocked(id int64) {
	delete(p.pending, id)
	if len(p.pending) == 0 && p.peakPending >= 64 {
		p.pending = map[int64]chan frame{}
		p.peakPending = 0
	}
}

func (p *Peer) writeValue(v any) error {
	buf := bufPool.Get().(*bytes.Buffer)
	buf.Reset()
	err := json.NewEncoder(buf).Encode(v)
	if err != nil {
		if buf.Cap() <= 64<<10 {
			bufPool.Put(buf)
		}
		return err
	}
	p.wmu.Lock()
	_, err = p.w.Write(buf.Bytes())
	p.wmu.Unlock()
	if buf.Cap() <= 64<<10 {
		bufPool.Put(buf)
	}
	return err
}

// Call sends a request and waits for its response.
func (p *Peer) Call(method string, params any, out any) error {
	id := p.nextID.Add(1)
	ch := make(chan frame, 1)
	p.pmu.Lock()
	p.pending[id] = ch
	if len(p.pending) > p.peakPending {
		p.peakPending = len(p.pending)
	}
	p.pmu.Unlock()
	if err := p.writeValue(outFrame{ID: id, Method: method, Params: params}); err != nil {
		p.pmu.Lock()
		p.deletePendingLocked(id)
		p.pmu.Unlock()
		return err
	}
	select {
	case f := <-ch:
		if f.Error != "" {
			return errors.New(f.Error)
		}
		if out != nil && len(f.Result) > 0 {
			return json.Unmarshal(f.Result, out)
		}
		return nil
	case <-p.closed:
		p.pmu.Lock()
		p.deletePendingLocked(id)
		p.pmu.Unlock()
		return io.ErrClosedPipe
	}
}

// Emit sends a fire-and-forget event.
func (p *Peer) Emit(event string, data any) error {
	return p.writeValue(outFrame{Event: event, Data: data})
}

func (p *Peer) Done() <-chan struct{} { return p.closed }

func (p *Peer) close() { p.once.Do(func() { close(p.closed) }) }
