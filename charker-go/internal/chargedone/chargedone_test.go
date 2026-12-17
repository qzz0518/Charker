package chargedone

import (
	"encoding/json"
	"io"
	"testing"
	"time"

	"charker/internal/product"
)

var start = time.Unix(1_800_000_000, 0)

// reading puts watts on the 160W's ports at 5 V. A nil value leaves the
// port on with no voltage, as an empty port reads.
func reading(at float64, watts ...*float64) product.Reading {
	r := product.Reading{Product: product.ProductA2687, ReceivedAt: start.Add(time.Duration(at * float64(time.Second)))}
	for _, w := range watts {
		if w == nil {
			r.Ports = append(r.Ports, product.PortReading{Enabled: true, Status: 1})
			continue
		}
		r.Ports = append(r.Ports, product.PortReading{Enabled: true, Status: 1, Volts: 5, Amps: *w / 5, Watts: *w})
	}
	return r
}

func w(v float64) *float64 { return &v }

func ports(f []Finished) []product.PortID {
	out := []product.PortID{}
	for _, x := range f {
		out = append(out, x.Port)
	}
	return out
}

func detector() *Detector { return &Detector{Threshold: 1, Duration: time.Minute} }

func TestFiresOnceAfterStayingBelowForTheWholeDuration(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(18)))
	d.Observe(reading(6, w(0.5)))
	if got := d.Observe(reading(60, w(0.5))); len(got) != 0 {
		t.Fatalf("fired early: %v", ports(got))
	}
	if got := ports(d.Observe(reading(66, w(0.5)))); len(got) != 1 || got[0] != product.PortC1 {
		t.Fatalf("fired %v, want [C1]", got)
	}
	if got := d.Observe(reading(200, w(0.5))); len(got) != 0 {
		t.Fatalf("fired again: %v", ports(got))
	}
}

func TestRisingAboveTheThresholdRestartsTheClock(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(18)))
	d.Observe(reading(10, w(0.5)))
	d.Observe(reading(50, w(1.5)))
	if got := d.Observe(reading(80, w(0.5))); len(got) != 0 {
		t.Fatal("fired before the restarted clock ran out")
	}
	if got := d.Observe(reading(120, w(0.5))); len(got) != 0 {
		t.Fatal("fired before the restarted clock ran out")
	}
	if got := d.Observe(reading(140, w(0.5))); len(got) != 1 {
		t.Fatal("did not fire after the restarted clock")
	}
}

func TestHoveringJustAboveTheThresholdDoesNotArm(t *testing.T) {
	d := detector()
	for i := 0; i < 100; i++ {
		v := 1.5
		if i%2 == 1 {
			v = 0.8
		}
		if got := d.Observe(reading(float64(i)*6, w(v))); len(got) != 0 {
			t.Fatalf("fired at reading %d", i)
		}
	}
}

func TestUnpluggingIsNotFinishing(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(18)))
	d.Observe(reading(6, nil))
	if got := d.Observe(reading(120, nil)); len(got) != 0 {
		t.Fatal("an empty port fired")
	}
	if got := d.Observe(reading(400, w(0.5))); len(got) != 0 {
		t.Fatal("a new device fired before charging")
	}
	off := reading(500)
	off.Ports = []product.PortReading{{}}
	d.Observe(reading(450, w(18)))
	d.Observe(off)
	if got := d.Observe(reading(600, w(0.5))); len(got) != 0 {
		t.Fatal("a switched-off port fired")
	}
}

func TestADeviceThatStopsDrawingWhenFullFinishes(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(10)))
	d.Observe(reading(6, w(0)))
	if got := d.Observe(reading(66, w(0))); len(got) != 1 {
		t.Fatal("a full device drawing 0 A did not finish")
	}
}

func TestAGapInTheReadingsRestartsTheClock(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(18)))
	d.Observe(reading(6, w(0.5)))
	if got := d.Observe(reading(600, w(0.5))); len(got) != 0 {
		t.Fatal("fired across a gap")
	}
	if got := d.Observe(reading(660, w(0.5))); len(got) != 1 {
		t.Fatal("did not fire a minute after the gap")
	}
}

func TestPortsAreIndependent(t *testing.T) {
	d := detector()
	d.Observe(reading(0, w(18), w(30)))
	d.Observe(reading(10, w(0.5), w(30)))
	if got := ports(d.Observe(reading(70, w(0.5), w(0.5)))); len(got) != 1 || got[0] != product.PortC1 {
		t.Fatalf("got %v, want [C1]", got)
	}
	if got := ports(d.Observe(reading(130, w(0.5), w(0.5)))); len(got) != 1 || got[0] != product.PortC2 {
		t.Fatalf("got %v, want [C2]", got)
	}
}

func TestWebhookURL(t *testing.T) {
	for _, ok := range []string{" https://sctapi.ftqq.com/KEY.send ", "http://192.168.1.10:8123/api/webhook/x"} {
		if _, valid := WebhookURL(ok); !valid {
			t.Errorf("%q refused", ok)
		}
	}
	for _, bad := range []string{"file:///etc/passwd", "ftp://example.com", "example.com", ""} {
		if _, valid := WebhookURL(bad); valid {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestRequestBody(t *testing.T) {
	u, _ := WebhookURL("https://example.com/hook")
	req, err := Request(u, Event{Title: "C1 充满了", Device: "Anker Prime 160W", Port: "C1", Voltage: 5.0123, Current: 0.1, Power: 0.4947, At: start})
	if err != nil {
		t.Fatal(err)
	}
	if req.Method != "POST" || req.Header.Get("Content-Type") != "application/json" {
		t.Fatalf("%s %s", req.Method, req.Header.Get("Content-Type"))
	}
	data, _ := io.ReadAll(req.Body)
	var body map[string]any
	if err := json.Unmarshal(data, &body); err != nil {
		t.Fatal(err)
	}
	if body["title"] != "C1 充满了" || body["desp"] != "Anker Prime 160W" || body["body"] != "Anker Prime 160W" || body["port"] != "C1" {
		t.Errorf("body %s", data)
	}
	if body["power"] != 0.49 || body["current"] != 0.1 || body["time"] != "2027-01-15T08:00:00Z" {
		t.Errorf("body %s", data)
	}
}
