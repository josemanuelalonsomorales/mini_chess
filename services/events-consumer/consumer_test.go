package main

import (
	"context"
	"errors"
	"fmt"
	"github.com/segmentio/kafka-go"
	"testing"
	"time"
)

func TestRecoverBroker(t *testing.T) {
	permanent := errors.New("invalid message")
	calls := 0
	err := recoverBroker(context.Background(), "games.events", 0, func() error {
		calls++
		if calls == 1 {
			return fmt.Errorf("fetch: %w", kafka.NotLeaderForPartition)
		}
		return permanent
	})
	if !errors.Is(err, permanent) || calls != 2 {
		t.Fatalf("calls=%d err=%v", calls, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	err = recoverBroker(ctx, "users.events", time.Hour, func() error { cancel(); return kafka.NotLeaderForPartition })
	if err != nil {
		t.Fatal(err)
	}
}
