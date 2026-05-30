package config

import (
	"fmt"
	"os"
	"sync"

	"github.com/BurntSushi/toml"
)

type Config struct {
	Database Database `toml:"database"`
	Llama    Llama    `toml:"llama"`
}

type Database struct {
	Host     string `toml:"host"`
	Port     int    `toml:"port"`
	User     string `toml:"user"`
	Password string `toml:"password"`
	Name     string `toml:"name"`
}

type Llama struct {
	BaseURL string `toml:"base_url"`
}

var (
	mu        sync.Mutex
	current   Config
	loaded    bool
	path      string
	callbacks []func(Config)
)

func Load(p string) error {
	mu.Lock()
	path = p
	mu.Unlock()
	return reload()
}

func Reload() error {
	return reload()
}

func OnChange(fn func(Config)) {
	mu.Lock()
	callbacks = append(callbacks, fn)
	c := current
	isLoaded := loaded
	mu.Unlock()

	if isLoaded {
		fn(c)
	}
}

func reload() error {
	mu.Lock()
	p := path
	mu.Unlock()

	if p == "" {
		return fmt.Errorf("config: Load must be called before Reload")
	}

	data, err := os.ReadFile(p)
	if err != nil {
		return fmt.Errorf("read %s: %w", p, err)
	}
	var c Config
	if err := toml.Unmarshal(data, &c); err != nil {
		return fmt.Errorf("parse %s: %w", p, err)
	}
	if err := c.validate(); err != nil {
		return fmt.Errorf("validate %s: %w", p, err)
	}

	mu.Lock()
	current = c
	loaded = true
	cbs := append([]func(Config){}, callbacks...)
	mu.Unlock()

	for _, fn := range cbs {
		fn(c)
	}
	return nil
}

func (c *Config) validate() error {
	if c.Database.Host == "" {
		return fmt.Errorf("database.host must be set")
	}
	if c.Database.Port <= 0 {
		return fmt.Errorf("database.port must be > 0")
	}
	if c.Database.Name == "" {
		return fmt.Errorf("database.name must be set")
	}
	if c.Database.User == "" {
		return fmt.Errorf("database.user must be set")
	}
	if c.Database.Password == "" {
		return fmt.Errorf("database.password must be set")
	}
	if c.Llama.BaseURL == "" {
		return fmt.Errorf("llama.base_url must be set")
	}
	return nil
}
