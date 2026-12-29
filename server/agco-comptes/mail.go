package main

import (
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"mime"
	"net"
	"net/smtp"
	"strings"
	"time"
)

// Mailer envoie les codes de connexion et les avis d'invitation.
type Mailer interface {
	Send(to, subject, body string) error
}

// SMTPMailer passe par un relais SMTP authentifié (port 587 avec STARTTLS, ou
// 465 en TLS direct).
type SMTPMailer struct {
	Host, User, Password, From string
	Port                       int
}

func (m SMTPMailer) Send(to, subject, body string) error {
	msg := strings.Join([]string{
		"From: " + m.From,
		"To: " + to,
		"Subject: " + mime.QEncoding.Encode("utf-8", subject),
		"Date: " + time.Now().Format(time.RFC1123Z),
		"MIME-Version: 1.0",
		"Content-Type: text/plain; charset=utf-8",
		"Content-Transfer-Encoding: 8bit",
		"", body,
	}, "\r\n")
	addr := net.JoinHostPort(m.Host, fmt.Sprint(m.Port))
	from := m.From
	if i := strings.LastIndex(from, "<"); i >= 0 {
		from = strings.TrimSuffix(from[i+1:], ">")
	}
	// Délais bornés : un relais injoignable (adresse IPv6 sans route, pare-feu muet) ferait sinon attendre
	// la demande de code sans fin.
	d := net.Dialer{Timeout: smtpDialTimeout}
	var conn net.Conn
	var err error
	if m.Port == 465 {
		conn, err = tls.DialWithDialer(&d, "tcp", addr, &tls.Config{ServerName: m.Host})
	} else {
		conn, err = d.Dial("tcp", addr)
	}
	if err != nil {
		return err
	}
	_ = conn.SetDeadline(time.Now().Add(smtpExchangeTimeout))
	c, err := smtp.NewClient(conn, m.Host)
	if err != nil {
		conn.Close()
		return err
	}
	defer c.Close()
	if m.Port != 465 {
		if ok, _ := c.Extension("STARTTLS"); !ok {
			return errors.New("le relais SMTP ne propose pas STARTTLS")
		}
		if err := c.StartTLS(&tls.Config{ServerName: m.Host}); err != nil {
			return err
		}
	}
	if err := c.Auth(smtp.PlainAuth("", m.User, m.Password, m.Host)); err != nil {
		return err
	}
	if err := c.Mail(from); err != nil {
		return err
	}
	if err := c.Rcpt(to); err != nil {
		return err
	}
	w, err := c.Data()
	if err != nil {
		return err
	}
	if _, err := w.Write([]byte(msg)); err != nil {
		return err
	}
	if err := w.Close(); err != nil {
		return err
	}
	return c.Quit()
}

var (
	smtpDialTimeout     = 15 * time.Second
	smtpExchangeTimeout = 45 * time.Second
)

// JournalMailer écrit les messages dans le journal du service au lieu de les
// envoyer. Réservé à un essai local, choisi explicitement (MAIL=journal).
type JournalMailer struct{}

func (JournalMailer) Send(to, subject, body string) error {
	log.Printf("e-mail (journal, non envoyé) à %s : %s\n%s", to, subject, body)
	return nil
}
