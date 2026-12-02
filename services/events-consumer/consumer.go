package main

import (
	"context"
	"errors"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
	"log"
	"mini-chess/proto/telemetry"
	"time"

	"github.com/segmentio/kafka-go"
)

// Handler procesa un mensaje recibido de Kafka.
type Handler func(ctx context.Context, msg kafka.Message) error

// Consume se suscribe a un tópico mediante un grupo de consumidores.
func Consume(
	ctx context.Context,
	brokers []string,
	topic string,
	groupID string,
	handler Handler,
) error {
	return recoverBroker(ctx, topic, time.Second, func() error {
		return consumeGroup(ctx, brokers, topic, groupID, handler)
	})
}

// Reabre solo el lector afectado. El grupo retoma el último offset confirmado.
func recoverBroker(ctx context.Context, topic string, delay time.Duration, consume func() error) error {
	for ctx.Err() == nil {
		err := consume()
		var brokerErr kafka.Error
		if !errors.As(err, &brokerErr) || !brokerErr.Temporary() {
			return err
		}
		log.Printf("Error temporal de Kafka en %s: %v. Reconectando lector.", topic, err)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(delay):
		}
	}
	return nil
}

func consumeGroup(ctx context.Context, brokers []string, topic, groupID string, handler Handler) error {
	reader := kafka.NewReader(kafka.ReaderConfig{
		Brokers:     brokers,
		Topic:       topic,
		GroupID:     groupID,
		StartOffset: kafka.FirstOffset,
		MinBytes:    1,
		MaxBytes:    10e6,
	})

	defer reader.Close()

	log.Printf(
		"Consumidor iniciado: tópico=%s, grupo=%s",
		topic,
		groupID,
	)

	for {
		msg, err := reader.FetchMessage(ctx)

		if err != nil {
			if errors.Is(err, context.Canceled) {
				log.Printf("Consumidor detenido: %s", topic)
				return nil
			}
			return err
		}

		log.Printf(
			"Mensaje recibido: tópico=%s, partición=%d, offset=%d",
			msg.Topic,
			msg.Partition,
			msg.Offset,
		)

		// Procesar antes de confirmar el offset.
		headers := propagation.MapCarrier{}
		for _, h := range msg.Headers {
			headers.Set(h.Key, string(h.Value))
		}
		parent := otel.GetTextMapPropagator().Extract(ctx, headers)
		process, span := telemetry.Messaging(parent, topic, "process", trace.SpanKindConsumer)
		err = processWithRetry(process, handler, msg, 3)
		telemetry.End(span, err)
		if err != nil {
			log.Printf(
				"Mensaje no procesado; offset sin confirmar: %v",
				err,
			)
			return err
		}

		// Confirmar únicamente después del procesamiento exitoso.
		if err := reader.CommitMessages(ctx, msg); err != nil {
			return err
		}

		log.Printf(
			"Mensaje confirmado: tópico=%s, offset=%d",
			msg.Topic,
			msg.Offset,
		)
	}
}

// processWithRetry reintenta el procesamiento hasta alcanzar el límite.
func processWithRetry(
	ctx context.Context,
	handler Handler,
	msg kafka.Message,
	attempts int,
) error {
	var err error

	for i := 1; i <= attempts; i++ {
		if err = handler(ctx, msg); err == nil {
			return nil
		}

		log.Printf(
			"Intento %d/%d fallido: %v",
			i,
			attempts,
			err,
		)

		if i < attempts {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(time.Duration(i) * 500 * time.Millisecond):
			}
		}
	}

	return err
}
