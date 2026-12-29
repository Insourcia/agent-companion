package main

import (
	"net"
	"testing"
	"time"
)

// Un relais qui accepte la connexion puis se tait ne bloque pas la demande de code.
func TestRelaisMuetBorne(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			defer c.Close()
		}
	}()
	old := smtpExchangeTimeout
	smtpExchangeTimeout = 300 * time.Millisecond
	defer func() { smtpExchangeTimeout = old }()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	m := SMTPMailer{Host: "127.0.0.1", User: "u", Password: "p", From: "a@b.c"}
	m.Port = atoiOr(port)
	start := time.Now()
	if err := m.Send("x@y.z", "s", "b"); err == nil {
		t.Fatal("envoi réussi sur un relais muet")
	}
	if time.Since(start) > 3*time.Second {
		t.Errorf("attente de %v", time.Since(start))
	}
}

func atoiOr(s string) int {
	n := 0
	for _, r := range s {
		n = n*10 + int(r-'0')
	}
	return n
}
