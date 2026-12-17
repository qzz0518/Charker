package app

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"charker/internal/chargedone"
	"charker/internal/product"

	"github.com/egoist/mygo"
)

// The charge complete alert (#6), as AppModel's: one detector, since one
// charger is read at a time, started over whenever that changes.

// ChargeDoneState is AppState.chargeDone.
type ChargeDoneState struct {
	// WebhookError is why the last POST to the user's URL failed, a
	// sentence in the page's language; empty after one that worked.
	WebhookError string `json:"webhookError,omitempty"`
}

type chargeDoneModel struct {
	mu           sync.Mutex
	detector     chargedone.Detector
	product      product.ChargerProduct
	device       string
	lastAt       time.Time
	webhookError string
}

var chargeDoneModels sync.Map // *App -> *chargeDoneModel

func (a *App) chargeDone() *chargeDoneModel {
	m, _ := chargeDoneModels.LoadOrStore(a, &chargeDoneModel{})
	return m.(*chargeDoneModel)
}

// chargeDoneIDPrefix marks the alert's notifications, so a click on one
// opens the main window.
const chargeDoneIDPrefix = "charge-done-"

// checkChargeDone feeds one live reading (not the simulator's). device names
// the charger; a different one starts the detector over.
func (a *App) checkChargeDone(r product.Reading, device string) {
	p := a.Prefs()
	if !p.ChargeDoneAlertEnabled {
		return
	}
	m := a.chargeDone()
	m.mu.Lock()
	if r.ReceivedAt.Equal(m.lastAt) {
		m.mu.Unlock()
		return
	}
	m.lastAt = r.ReceivedAt
	if m.product != r.Product || m.device != device {
		m.product, m.device = r.Product, device
		m.detector.Reset()
	}
	m.detector.Threshold = float64(p.ChargeDoneWatts)
	m.detector.Duration = time.Duration(p.ChargeDoneMinutes) * time.Minute
	finished := m.detector.Observe(r)
	m.mu.Unlock()

	for _, f := range finished {
		log.Printf("app: charge done on %s at %.2f W", f.Port, f.Reading.Watts)
		a.deliverChargeDone(chargedone.Event{
			Title:   a.chargeDoneTitle(f.Port, p.PortNicknames),
			Device:  r.Product.DisplayName(),
			Port:    string(f.Port),
			Voltage: f.Reading.Volts,
			Current: f.Reading.Amps,
			Power:   f.Reading.Watts,
			At:      r.ReceivedAt,
		})
	}
}

func (a *App) chargeDoneTitle(port product.PortID, nicknames []string) string {
	nickname := ""
	for i, id := range product.PortIDs {
		if id == port && i < len(nicknames) {
			nickname = strings.TrimSpace(nicknames[i])
		}
	}
	if nickname == "" {
		return fmt.Sprintf(a.tr(translated{"%s 充满了", "%s is charged"}), port)
	}
	return fmt.Sprintf(a.tr(translated{"%s（%s）充满了", "%s (%s) is charged"}), nickname, port)
}

func (a *App) deliverChargeDone(e chargedone.Event) {
	if mygo.App.IsReady() && mygo.NotificationsSupported() {
		note := mygo.NewNotification(mygo.NotificationOptions{
			ID:    chargeDoneIDPrefix + fmt.Sprint(e.At.UnixNano()),
			Title: e.Title,
			Body:  e.Device,
		})
		go func() {
			if err := note.Show(); err != nil {
				log.Printf("app: charge done notification: %v", err)
			}
		}()
	}
	u, ok := chargedone.WebhookURL(a.Prefs().ChargeDoneWebhookURL)
	if !ok {
		return
	}
	go func() {
		failure := a.postChargeDone(u.String(), e)
		m := a.chargeDone()
		m.mu.Lock()
		m.webhookError = failure
		m.mu.Unlock()
		if failure != "" {
			log.Printf("app: charge done webhook: %s", failure)
		}
		a.publishNow()
	}()
}

// postChargeDone returns "" when the URL took the alert, otherwise why not.
func (a *App) postChargeDone(rawURL string, e chargedone.Event) string {
	u, ok := chargedone.WebhookURL(rawURL)
	if !ok {
		return ""
	}
	req, err := chargedone.Request(u, e)
	if err != nil {
		return fmt.Sprintf(a.tr(translated{"推送失败：%s", "Push failed: %s"}), err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	resp, err := http.DefaultClient.Do(req.WithContext(ctx))
	if err != nil {
		return fmt.Sprintf(a.tr(translated{"推送失败：%s", "Push failed: %s"}), err)
	}
	resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Sprintf(a.tr(translated{"推送网址返回了 %d", "The push URL answered %d"}), resp.StatusCode)
	}
	return ""
}

func (a *App) chargeDoneStateLocked() ChargeDoneState {
	m := a.chargeDone()
	m.mu.Lock()
	defer m.mu.Unlock()
	return ChargeDoneState{WebhookError: m.webhookError}
}

// SendTestChargeDoneAlert sends the notification and POST a real alert
// sends, so the URL can be checked without waiting for a phone to fill up.
func (s *Charker) SendTestChargeDoneAlert() (any, error) {
	a := s.app
	a.mu.Lock()
	device := a.activeProductLocked().DisplayName()
	a.mu.Unlock()
	a.deliverChargeDone(chargedone.Event{
		Title:   a.tr(translated{"测试：C1 充满了", "Test: C1 is charged"}),
		Device:  device,
		Port:    "C1",
		Voltage: 5,
		Current: 0.1,
		Power:   0.5,
		At:      time.Now(),
	})
	return nil, nil
}
