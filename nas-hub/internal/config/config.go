package config

import (
	"fmt"
	"os"
	"path/filepath"

	"gopkg.in/yaml.v3"
)

type Config struct {
	Server       ServerConfig   `yaml:"server"`
	Storage      StorageConfig  `yaml:"storage"`
	DeepSeek     DeepSeekConfig `yaml:"deepseek"`
	MCPUpstreams []MCPUpstream  `yaml:"mcp_upstreams"`
}

type ServerConfig struct {
	ListenAddr     string                `yaml:"listen_addr"`
	MDNSService    string                `yaml:"mdns_service"`
	ReviewPasscode string                `yaml:"review_passcode"`
	AuthTokens     map[string]DeviceAuth `yaml:"auth_tokens"`
}

// DeviceAuth binds a device Bearer token to its permitted memory/event scopes (Spec-6).
// Supports both legacy `dev_husband: "tok"` and structured `{token, allowed_scopes}` YAML.
type DeviceAuth struct {
	Token         string   `yaml:"token"`
	AllowedScopes []string `yaml:"allowed_scopes"`
}

func (d *DeviceAuth) UnmarshalYAML(value *yaml.Node) error {
	if value.Kind == yaml.ScalarNode {
		d.Token = value.Value
		return nil
	}
	type rawDeviceAuth DeviceAuth
	var tmp rawDeviceAuth
	if err := value.Decode(&tmp); err != nil {
		return err
	}
	*d = DeviceAuth(tmp)
	return nil
}

// EffectiveAllowedScopes returns the configured scopes or a safe per-device default.
func DefaultAllowedScopes(deviceID string) []string {
	switch deviceID {
	case "dev_husband":
		return []string{"real:family", "real:husband"}
	case "dev_wife":
		return []string{"real:family", "real:wife"}
	default:
		return []string{"real:family"}
	}
}

func (d DeviceAuth) EffectiveScopes(deviceID string) []string {
	if len(d.AllowedScopes) > 0 {
		return d.AllowedScopes
	}
	return DefaultAllowedScopes(deviceID)
}

type StorageConfig struct {
	HotSSDDir                string `yaml:"hot_ssd_dir"`
	ColdHDDDir               string `yaml:"cold_hdd_dir"`
	ModelsStaticDir          string `yaml:"models_static_dir"`
	CoalesceWritesSingleDisk bool   `yaml:"coalesce_writes_single_disk"`
	DailyColdFlushCron       string `yaml:"daily_cold_flush_cron"`
}

type DeepSeekConfig struct {
	BaseURL      string `yaml:"base_url"`
	APIKey       string `yaml:"api_key"`
	DistillModel string `yaml:"distill_model"`
	DistillCron  string `yaml:"distill_cron"`
}

type MCPUpstream struct {
	ID              string `yaml:"id"`
	Endpoint        string `yaml:"endpoint"`
	Token           string `yaml:"token"`
	DefaultDelivery string `yaml:"default_delivery"`
	Enabled         bool   `yaml:"enabled"`
}

func Default() *Config {
	return &Config{
		Server: ServerConfig{
			ListenAddr:  "0.0.0.0:8090",
			MDNSService: "_familyai._tcp",
			AuthTokens:  map[string]DeviceAuth{},
		},
		Storage: StorageConfig{
			HotSSDDir:          "./data/hot",
			ColdHDDDir:         "./data/archive",
			ModelsStaticDir:    "./data/models",
			DailyColdFlushCron: "30 3 * * *",
		},
		DeepSeek: DeepSeekConfig{
			BaseURL:      "https://api.deepseek.com/anthropic",
			DistillModel: "deepseek-flash",
			DistillCron:  "15 3 * * *",
		},
	}
}

// Load reads YAML config and expands ${ENV_VAR} references without logging secrets.
func Load(path string) (*Config, error) {
	cfg := Default()
	if path == "" {
		return cfg, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read config: %w", err)
	}
	expanded := os.ExpandEnv(string(raw))
	if err := yaml.Unmarshal([]byte(expanded), cfg); err != nil {
		return nil, fmt.Errorf("parse config: %w", err)
	}
	if cfg.Server.ListenAddr == "" {
		cfg.Server.ListenAddr = "0.0.0.0:8090"
	}
	if cfg.Server.MDNSService == "" {
		cfg.Server.MDNSService = "_familyai._tcp"
	}
	if cfg.DeepSeek.BaseURL == "" {
		cfg.DeepSeek.BaseURL = "https://api.deepseek.com/anthropic"
	}
	if cfg.DeepSeek.DistillModel == "" {
		cfg.DeepSeek.DistillModel = "deepseek-flash"
	}
	return cfg, nil
}

func (c *Config) HotDBPath() string {
	return filepath.Join(c.Storage.HotSSDDir, "family_hub.sqlite")
}

func (c *Config) CASDir() string {
	return filepath.Join(c.Storage.HotSSDDir, "cas")
}

// VoicepacksStaticDir lives on hot SSD (Spec-9) so routine Wi-Fi handshakes never spin up cold HDDs.
func (c *Config) VoicepacksStaticDir() string {
	return filepath.Join(c.Storage.HotSSDDir, "voicepacks")
}
