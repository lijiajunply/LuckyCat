package clash

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"testing"
	"time"
)

func TestLuckyProxyShareOptionalAuthentication(t *testing.T) {
	if err := Setup(testOptions(t)); err != nil {
		t.Fatal(err)
	}
	service, err := NewService(newRecordingPlatform())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = service.Close() })
	if err := service.Start(helloYAML); err != nil {
		t.Fatal(err)
	}
	port, err := startProxyShareOnAFreePort(t, func(port int32) error { return service.StartProxyShare(port, "", "") })
	if err != nil {
		t.Fatal(err)
	}
	var status struct {
		Enabled                bool `json:"enabled"`
		AuthenticationRequired bool `json:"authenticationRequired"`
	}
	if err := json.Unmarshal([]byte(service.ProxyShareStatusJSON()), &status); err != nil || !status.Enabled || status.AuthenticationRequired {
		t.Fatalf("status %+v, error %v", status, err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) }))
	defer server.Close()
	proxy := &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}
	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(proxy)}, Timeout: 2 * time.Second}
	response, err := client.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNoContent {
		t.Fatalf("HTTP status %d", response.StatusCode)
	}
	conn, err := net.DialTimeout("tcp4", proxy.Host, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Second))
	if _, err := conn.Write([]byte{5, 1, 0}); err != nil {
		t.Fatal(err)
	}
	answer := make([]byte, 2)
	if _, err := io.ReadFull(conn, answer); err != nil {
		t.Fatal(err)
	}
	if answer[0] != 5 || answer[1] != 0 {
		t.Fatalf("SOCKS method %v", answer)
	}
	_ = conn.Close()
	if err := service.Reload(helloYAML); err != nil {
		t.Fatalf("reload with proxy sharing: %v", err)
	}
	if err := json.Unmarshal([]byte(service.ProxyShareStatusJSON()), &status); err != nil || !status.Enabled || status.AuthenticationRequired {
		t.Fatalf("status after reload %+v, error %v", status, err)
	}
	assertTCPListenerReachable(t, port, true)
}

func TestLuckyProxyShareOptionalAuthenticationThroughAPI(t *testing.T) {
	if err := Setup(testOptions(t)); err != nil {
		t.Fatal(err)
	}
	service, err := NewService(newRecordingPlatform())
	if err != nil {
		t.Fatal(err)
	}
	if err := service.Start(helloYAML); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = service.Close() })
	path := shortClashSocketPath(t)
	if err := startControlPlane(nil, path); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stopClashAPI(path) })
	client, err := NewAPIClientWithOptions(path, newRecordingClashAPIHandler(), &APIClientOptions{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(client.Close)
	_, err = startProxyShareOnAFreePort(t, func(port int32) error { return client.StartProxyShare(port, "", "") })
	if err != nil {
		t.Fatal(err)
	}
	payload, err := client.GetProxyShareStatus()
	if err != nil {
		t.Fatal(err)
	}
	var status struct {
		Enabled                bool `json:"enabled"`
		AuthenticationRequired bool `json:"authenticationRequired"`
	}
	if err := json.Unmarshal([]byte(payload), &status); err != nil || !status.Enabled || status.AuthenticationRequired {
		t.Fatalf("status %+v, error %v", status, err)
	}
	if err := client.StopProxyShare(); err != nil {
		t.Fatal(err)
	}
}

// Switching authentication must replace the listener's policy, including after reload.
func TestLuckyProxyShareAuthenticationTransitions(t *testing.T) {
	if err := Setup(testOptions(t)); err != nil {
		t.Fatal(err)
	}
	service, err := NewService(newRecordingPlatform())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = service.Close() })
	if err := service.Start(helloYAML); err != nil {
		t.Fatal(err)
	}
	port, err := startProxyShareOnAFreePort(t, func(port int32) error {
		return service.StartProxyShare(port, "", "")
	})
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	for _, required := range []bool{true, false, true} {
		username, password := "", ""
		if required {
			username, password = "user", "password"
		}
		if err := service.StartProxyShare(int32(port), username, password); err != nil {
			t.Fatal(err)
		}
		if err := service.Reload(helloYAML); err != nil {
			t.Fatal(err)
		}
		var status proxyShareStatus
		if err := json.Unmarshal([]byte(service.ProxyShareStatusJSON()), &status); err != nil ||
			!status.Enabled || status.AuthenticationRequired != required {
			t.Fatalf("authentication=%v: status %+v, error %v", required, status, err)
		}
		for _, credentials := range []string{"", "wrong", "password"} {
			proxy := &url.URL{Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port))}
			if credentials != "" {
				proxy.User = url.UserPassword("user", credentials)
			}
			transport := &http.Transport{Proxy: http.ProxyURL(proxy), DisableKeepAlives: true}
			client := &http.Client{Transport: transport, Timeout: 2 * time.Second}
			response, err := client.Get(server.URL)
			transport.CloseIdleConnections()
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			want := http.StatusNoContent
			if required && credentials != "password" {
				want = http.StatusProxyAuthRequired
				if credentials != "" {
					want = http.StatusForbidden
				}
			}
			if response.StatusCode != want {
				t.Fatalf("authentication=%v, credential mode=%q: HTTP %d, want %d", required, credentials, response.StatusCode, want)
			}
		}
		conn, err := net.DialTimeout("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.SetDeadline(time.Now().Add(time.Second))
		_, writeError := conn.Write([]byte{5, 2, 0, 2})
		answer := make([]byte, 2)
		_, readError := io.ReadFull(conn, answer)
		conn.Close()
		method := byte(0)
		if required {
			method = 2
		}
		if writeError != nil || readError != nil || answer[0] != 5 || answer[1] != method {
			t.Fatalf("authentication=%v: SOCKS method %v, write=%v read=%v", required, answer, writeError, readError)
		}
	}
}
