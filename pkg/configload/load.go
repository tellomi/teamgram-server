// Package configload loads service yaml the way the process entrypoints do.
// ${TELLOMI_OTEL_ENDPOINT} is expanded from the environment. An empty value
// disables trace export so go-zero does not dial the unexpanded placeholder.
package configload

import (
	"os"
	"reflect"
	"strings"

	"github.com/zeromicro/go-zero/core/conf"
	"github.com/zeromicro/go-zero/core/logx"
	"github.com/zeromicro/go-zero/core/trace"
)

var (
	telemetryType = reflect.TypeOf(trace.Config{})
	logConfType   = reflect.TypeOf(logx.LogConf{})
)

// MustLoad reads path into v, expanding environment variables, and disables
// OTLP export when Telemetry.Endpoint is empty. TELLOMI_LOG_LEVEL, when it
// is debug, info, error, or severe, replaces Log.Level after the file is
// read. Production bind-mounts /app/etc2, so a Level line shipped in the
// image does not reach the process; the supervisor sets this variable for
// sync and bff.
func MustLoad(path string, v any) {
	conf.MustLoad(path, v, conf.UseEnv())
	normalizeTelemetry(v)
	applyLogLevel(v)
}

func normalizeTelemetry(v any) {
	rv := reflect.ValueOf(v)
	if rv.Kind() != reflect.Pointer || rv.IsNil() {
		return
	}
	walkTelemetry(rv.Elem())
}

func walkTelemetry(rv reflect.Value) {
	if !rv.IsValid() {
		return
	}
	switch rv.Kind() {
	case reflect.Pointer:
		if rv.IsNil() {
			return
		}
		walkTelemetry(rv.Elem())
	case reflect.Struct:
		if rv.Type() == telemetryType && rv.CanAddr() {
			normalizeTrace(rv.Addr().Interface().(*trace.Config))
			return
		}
		for i := 0; i < rv.NumField(); i++ {
			f := rv.Field(i)
			if !f.CanAddr() {
				continue
			}
			switch f.Kind() {
			case reflect.Struct, reflect.Pointer:
				walkTelemetry(f)
			}
		}
	}
}

func applyLogLevel(v any) {
	level := strings.ToLower(strings.TrimSpace(os.Getenv("TELLOMI_LOG_LEVEL")))
	switch level {
	case "debug", "info", "error", "severe":
	default:
		return
	}
	rv := reflect.ValueOf(v)
	if rv.Kind() != reflect.Pointer || rv.IsNil() {
		return
	}
	walkLogLevel(rv.Elem(), level)
}

func walkLogLevel(rv reflect.Value, level string) {
	if !rv.IsValid() {
		return
	}
	switch rv.Kind() {
	case reflect.Pointer:
		if rv.IsNil() {
			return
		}
		walkLogLevel(rv.Elem(), level)
	case reflect.Struct:
		if rv.Type() == logConfType && rv.CanAddr() {
			f := rv.FieldByName("Level")
			if f.IsValid() && f.CanSet() && f.Kind() == reflect.String {
				f.SetString(level)
			}
			return
		}
		for i := 0; i < rv.NumField(); i++ {
			f := rv.Field(i)
			if !f.CanAddr() {
				continue
			}
			switch f.Kind() {
			case reflect.Struct, reflect.Pointer:
				walkLogLevel(f, level)
			}
		}
	}
}

func normalizeTrace(c *trace.Config) {
	ep := strings.TrimSpace(os.ExpandEnv(c.Endpoint))
	if ep == "" || strings.Contains(ep, "${") {
		c.Endpoint = ""
		c.Disabled = true
		return
	}
	c.Endpoint = ep
}
