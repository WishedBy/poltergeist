package main

import (
	"context"
	"flag"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/WishedBy/poltergeist/config"
)

const defaultConfigPath = "/etc/poltergeist_wb/config.toml"

func main() {
	configPath := flag.String("config", defaultConfigPath, "path to config TOML")
	flag.Parse()

	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo})))

	if err := config.Load(*configPath); err != nil {
		slog.Error("config load failed", "path", *configPath, "err", err)
		os.Exit(1)
	}

	config.OnChange(func(c config.Config) {
		slog.Info("config applied",
			"db_host", c.Database.Host,
			"db_port", c.Database.Port,
			"db_name", c.Database.Name,
			"llama_url", c.Llama.BaseURL,
		)
	})

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	reloadCh := make(chan os.Signal, 1)
	signal.Notify(reloadCh, syscall.SIGHUP)
	defer signal.Stop(reloadCh)

	go func() {
		for range reloadCh {
			if err := config.Reload(); err != nil {
				slog.Error("config reload failed", "err", err)
			}
		}
	}()

	slog.Info("poltergeist started")
	<-ctx.Done()
	slog.Info("poltergeist shutting down")
}
