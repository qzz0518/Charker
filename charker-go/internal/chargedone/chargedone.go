// Package chargedone is CharkerCore's ChargeDoneDetector and
// ChargeDoneWebhook: it notices a port whose device has finished charging
// (#6) and builds the request the alert sends to the user's own URL.
package chargedone

import (
	"bytes"
	"encoding/json"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"charker/internal/product"
)

// ArmingMargin is how far over the threshold a port has to draw before it
// counts as charging, so a reading hovering on the line cannot fire again
// and again.
const ArmingMargin = 1.0

// MaximumGap is the longest pause between readings (sleep, a dropped link)
// the "below since" clock survives; it says nothing about the time between.
const MaximumGap = 120 * time.Second

// Finished is one port that has just finished charging.
type Finished struct {
	Port    product.PortID
	Reading product.PortReading
}

// Detector fires once for a port whose power fell below Threshold and stayed
// there for Duration, by reading time rather than by count, after it had
// been charging above it. A port switched off, or on with no voltage
// (nothing attached), was unplugged and starts over; a device still attached
// but drawing nothing (a full power bank) is below the threshold and
// finishes.
type Detector struct {
	Threshold float64
	Duration  time.Duration

	armed      map[product.PortID]bool
	belowSince map[product.PortID]time.Time
	lastAt     time.Time
}

// Observe feeds one reading and returns the ports that have just finished.
func (d *Detector) Observe(r product.Reading) []Finished {
	if d.armed == nil {
		d.armed = map[product.PortID]bool{}
		d.belowSince = map[product.PortID]time.Time{}
	}
	now := r.ReceivedAt
	if !d.lastAt.IsZero() && now.Sub(d.lastAt) > MaximumGap {
		d.belowSince = map[product.PortID]time.Time{}
	}
	d.lastAt = now

	ids := r.Product.PortIDs()
	present := map[product.PortID]bool{}
	var finished []Finished
	for i, p := range r.Ports {
		if i >= len(ids) {
			break
		}
		id := ids[i]
		present[id] = true
		if p.Status == 0 || p.Volts <= 3 {
			d.disarm(id)
			continue
		}
		if p.Watts >= d.Threshold+ArmingMargin {
			d.armed[id] = true
			delete(d.belowSince, id)
			continue
		}
		if !d.armed[id] {
			continue
		}
		if p.Watts >= d.Threshold {
			delete(d.belowSince, id)
			continue
		}
		since, ok := d.belowSince[id]
		if !ok {
			since = now
			d.belowSince[id] = since
		}
		if now.Sub(since) >= d.Duration {
			d.disarm(id)
			finished = append(finished, Finished{Port: id, Reading: p})
		}
	}
	for id := range d.armed {
		if !present[id] {
			d.disarm(id)
		}
	}
	return finished
}

// Reset forgets every port, for a charger or product change.
func (d *Detector) Reset() {
	d.armed = nil
	d.belowSince = nil
	d.lastAt = time.Time{}
}

func (d *Detector) disarm(id product.PortID) {
	delete(d.armed, id)
	delete(d.belowSince, id)
}

// Event is what one alert says.
type Event struct {
	Title   string
	Device  string
	Port    string
	Voltage float64
	Current float64
	Power   float64
	At      time.Time
}

// WebhookURL accepts only http and https URLs with a host.
func WebhookURL(text string) (*url.URL, bool) {
	u, err := url.Parse(strings.TrimSpace(text))
	if err != nil || u.Host == "" {
		return nil, false
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https":
		return u, true
	}
	return nil, false
}

// Request is the POST the alert sends: one JSON body whose title/desp
// ServerChan's own reference client sends, body is Bark's name for the text,
// and a home-made endpoint gets the readings too.
func Request(u *url.URL, e Event) (*http.Request, error) {
	body, err := json.Marshal(map[string]any{
		"title":   e.Title,
		"body":    e.Device,
		"desp":    e.Device,
		"device":  e.Device,
		"port":    e.Port,
		"voltage": json.Number(rounded(e.Voltage, 3)),
		"current": json.Number(rounded(e.Current, 3)),
		"power":   json.Number(rounded(e.Power, 2)),
		"time":    e.At.UTC().Format(time.RFC3339),
	})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, u.String(), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	return req, nil
}

func rounded(v float64, places int) string {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return "0"
	}
	s := strings.TrimRight(strings.TrimRight(strconv.FormatFloat(v, 'f', places, 64), "0"), ".")
	if s == "" || s == "-0" {
		return "0"
	}
	return s
}
