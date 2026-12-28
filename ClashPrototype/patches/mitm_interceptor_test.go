package clash

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"testing"
	"time"
)

func generateBridgeTestCA(t *testing.T) (string, string) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(42),
		Subject:               pkix.Name{CommonName: "LuckyClash Bridge Test CA", Organization: []string{"LuckyClash"}},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(825 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}))
}

func TestLuckyMitMBridgeConfigureAndClear(t *testing.T) {
	t.Cleanup(ClearMitM)
	certPEM, keyPEM := generateBridgeTestCA(t)

	cfg := `{"enabled":true,"captureTraffic":true,"hostnames":["*","api.example.com","-blocked.example.com"],"urlRewrites":[{"id":"1","pattern":"^https://api\\.example\\.com/a$","replacement":"https://api.example.com/b","action":"302"}]}`
	if err := ConfigureMitM(cfg, certPEM, keyPEM); err != nil {
		t.Fatalf("ConfigureMitM failed: %v", err)
	}

	var status struct {
		Enabled         bool `json:"enabled"`
		CaptureTraffic  bool `json:"captureTraffic"`
		HostnameCount   int  `json:"hostnameCount"`
		URLRewriteCount int  `json:"urlRewriteCount"`
	}
	if err := json.Unmarshal([]byte(MitMStatusJSON()), &status); err != nil {
		t.Fatal(err)
	}
	if !status.Enabled || !status.CaptureTraffic || status.HostnameCount != 1 || status.URLRewriteCount != 1 {
		t.Fatalf("unexpected MitM status: %+v", status)
	}

	ClearMitM()
	if err := json.Unmarshal([]byte(MitMStatusJSON()), &status); err != nil {
		t.Fatal(err)
	}
	if status.Enabled {
		t.Fatalf("expected MitM disabled after ClearMitM")
	}
}
