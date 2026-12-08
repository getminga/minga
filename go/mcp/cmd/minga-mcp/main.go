package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/getminga/minga/go/mcp/internal/bridge"
	"github.com/getminga/minga/go/mcp/internal/setup"
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, in io.Reader, out io.Writer, errOut io.Writer) int {
	if len(args) > 0 {
		switch args[0] {
		case "setup":
			return runSetup(args[1:], out, errOut, setup.DefaultDeps())
		case "doctor":
			return runDoctor(args[1:], out, errOut, setup.DefaultDeps())
		}
	}

	var (
		instanceID     string
		descriptorPath string
		projectPath    string
		runtimeDir     string
		strict         bool
		showVersion    bool
		showHelp       bool
	)

	fs := flag.NewFlagSet("minga-mcp", flag.ContinueOnError)
	fs.SetOutput(errOut)
	fs.StringVar(&instanceID, "instance", "", "connect only to the Minga instance with this core_instance_id")
	fs.StringVar(&descriptorPath, "descriptor", "", "connect using an explicit <core_instance_id>.json descriptor path")
	fs.StringVar(&projectPath, "project", "", "match a running Minga instance whose workspace_root matches this project path")
	fs.StringVar(&runtimeDir, "runtime-dir", "", "override the MCP runtime directory")
	fs.BoolVar(&strict, "strict", false, "exit nonzero with a structured candidate list if selection does not resolve to one live instance")
	fs.BoolVar(&showVersion, "version", false, "print version and exit")
	fs.BoolVar(&showHelp, "help", false, "print help and exit")
	fs.BoolVar(&showHelp, "h", false, "print help and exit")
	fs.BoolVar(&showVersion, "v", false, "print version and exit")
	fs.Usage = func() { printUsage(errOut) }

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if showHelp {
		printUsage(out)
		return 0
	}
	if showVersion {
		fmt.Fprintf(out, "minga-mcp %s\n", bridge.Version)
		return 0
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(errOut, "minga-mcp: unexpected argument %q\n", fs.Arg(0))
		printUsage(errOut)
		return 2
	}

	pwd, _ := os.Getwd()
	euid := uint32(os.Geteuid())

	srv := bridge.NewServer(bridge.Options{
		SelectOptions: bridge.SelectOptions{
			InstanceID:     instanceID,
			DescriptorPath: descriptorPath,
			ProjectPath:    projectPath,
			RuntimeDir:     runtimeDir,
			WorkingDir:     pwd,
		},
		Strict: strict,
	}, euid)

	if selErr := srv.Init(); selErr != nil {
		payload := map[string]any{
			"ok":          false,
			"code":        selErr.Code,
			"message":     selErr.Message,
			"runtime_dir": selErr.RuntimeDir,
			"candidates":  selErr.Candidates,
		}
		if encoded, err := json.Marshal(payload); err == nil {
			fmt.Fprintln(errOut, string(encoded))
		} else {
			fmt.Fprintf(errOut, "minga-mcp: %s\n", selErr.Error())
		}
		return 1
	}
	defer srv.Close()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	go func() {
		<-sigCh
		_ = srv.Close()
		os.Exit(0)
	}()

	if err := srv.Serve(in, out); err != nil {
		fmt.Fprintf(errOut, "minga-mcp: stdio error: %v\n", err)
		return 1
	}
	return 0
}

func runSetup(args []string, out io.Writer, errOut io.Writer, deps setup.Deps) int {
	var (
		scope      string
		apply      bool
		jsonOut    bool
		projectDir string
		mingaBin   string
		configPath string
		showHelp   bool
	)

	var targets []string
	explicitScope := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "-h" || arg == "--help":
			showHelp = true
		case arg == "--apply":
			apply = true
		case arg == "--json":
			jsonOut = true
		case arg == "--scope":
			if i+1 >= len(args) {
				return emitSetupError(errOut, jsonOut, "--scope requires a value (user or project)", 2)
			}
			i++
			scope = args[i]
			explicitScope = true
		case strings.HasPrefix(arg, "--scope="):
			scope = strings.TrimPrefix(arg, "--scope=")
			explicitScope = true
		case arg == "--project":
			if i+1 >= len(args) {
				return emitSetupError(errOut, jsonOut, "--project requires a path", 2)
			}
			i++
			projectDir = args[i]
		case strings.HasPrefix(arg, "--project="):
			projectDir = strings.TrimPrefix(arg, "--project=")
		case arg == "--minga-bin":
			if i+1 >= len(args) {
				return emitSetupError(errOut, jsonOut, "--minga-bin requires a path", 2)
			}
			i++
			mingaBin = args[i]
		case strings.HasPrefix(arg, "--minga-bin="):
			mingaBin = strings.TrimPrefix(arg, "--minga-bin=")
		case arg == "--config":
			if i+1 >= len(args) {
				return emitSetupError(errOut, jsonOut, "--config requires a path", 2)
			}
			i++
			configPath = args[i]
		case strings.HasPrefix(arg, "--config="):
			configPath = strings.TrimPrefix(arg, "--config=")
		case strings.HasPrefix(arg, "-"):
			return emitSetupError(errOut, jsonOut, fmt.Sprintf("unknown flag %q", arg), 2)
		default:
			targets = append(targets, arg)
		}
	}

	if showHelp {
		printSetupUsage(out)
		return 0
	}

	report, err := setup.RunSetup(setup.SetupOptions{
		Targets:       targets,
		Scope:         scope,
		Apply:         apply,
		ProjectDir:    projectDir,
		MingaBin:      mingaBin,
		ConfigPath:    configPath,
		ExplicitScope: explicitScope,
	}, deps)
	if err != nil {
		if jsonOut {
			_ = writeJSON(out, map[string]any{
				"ok":    false,
				"error": err.Error(),
			})
		} else {
			fmt.Fprintf(errOut, "minga-mcp setup: %v\n", err)
		}
		return 1
	}

	if jsonOut {
		if writeErr := writeJSON(out, report); writeErr != nil {
			fmt.Fprintf(errOut, "minga-mcp setup: %v\n", writeErr)
			return 1
		}
		if !report.OK {
			return 1
		}
		return 0
	}

	printSetupReport(out, report, len(targets) > 0)
	if !report.OK {
		return 1
	}
	return 0
}

func emitSetupError(errOut io.Writer, jsonOut bool, msg string, code int) int {
	if jsonOut {
		_ = writeJSON(errOut, map[string]any{
			"ok":    false,
			"error": msg,
		})
	} else {
		fmt.Fprintf(errOut, "minga-mcp setup: %s\n", msg)
	}
	return code
}

func runDoctor(args []string, out io.Writer, errOut io.Writer, deps setup.Deps) int {
	var (
		jsonOut    bool
		projectDir string
		runtimeDir string
		mingaBin   string
		configPath string
		showHelp   bool
	)

	fs := flag.NewFlagSet("minga-mcp doctor", flag.ContinueOnError)
	fs.SetOutput(errOut)
	fs.BoolVar(&jsonOut, "json", false, "emit structured JSON")
	fs.StringVar(&projectDir, "project", "", "project directory to inspect")
	fs.StringVar(&runtimeDir, "runtime-dir", "", "override the MCP runtime directory")
	fs.StringVar(&mingaBin, "minga-bin", "", "override the minga binary path")
	fs.StringVar(&configPath, "config", "", "override Minga config.exs path")
	fs.BoolVar(&showHelp, "help", false, "print help and exit")
	fs.BoolVar(&showHelp, "h", false, "print help and exit")
	fs.Usage = func() { printDoctorUsage(errOut) }

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if showHelp {
		printDoctorUsage(out)
		return 0
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(errOut, "minga-mcp doctor: unexpected argument %q\n", fs.Arg(0))
		printDoctorUsage(errOut)
		return 2
	}

	report, err := setup.RunDoctor(setup.DoctorOptions{
		ProjectDir: projectDir,
		RuntimeDir: runtimeDir,
		MingaBin:   mingaBin,
		ConfigPath: configPath,
	}, deps)
	if err != nil {
		if jsonOut {
			_ = writeJSON(out, map[string]any{
				"ok":    false,
				"error": err.Error(),
			})
		} else {
			fmt.Fprintf(errOut, "minga-mcp doctor: %v\n", err)
		}
		return 1
	}

	if jsonOut {
		if writeErr := writeJSON(out, report); writeErr != nil {
			fmt.Fprintf(errOut, "minga-mcp doctor: %v\n", writeErr)
			return 1
		}
		if !report.OK {
			return 1
		}
		return 0
	}

	printDoctorReport(out, report)
	if !report.OK {
		return 1
	}
	return 0
}

func writeJSON(w io.Writer, value any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(value)
}

func printSetupReport(w io.Writer, report setup.SetupReport, explicitTargets bool) {
	if !report.Applied {
		fmt.Fprintf(w, "Minga MCP setup (dry-run; pass --apply to write changes)\n")
	} else {
		fmt.Fprintf(w, "Minga MCP setup results\n")
	}
	fmt.Fprintf(w, "  minga binary: %s\n", report.MingaBin)
	fmt.Fprintf(w, "  scope:        %s\n", report.Scope)
	fmt.Fprintf(w, "  project dir:  %s\n\n", report.ProjectDir)

	anyShown := false
	for _, h := range report.Harnesses {
		if !report.Applied && !explicitTargets && !h.Detected {
			continue
		}
		anyShown = true
		printHarnessEntry(w, h, report.Applied)
	}

	if !anyShown {
		fmt.Fprintf(w, "No external harnesses detected automatically. Available targets:\n\n")
		for _, h := range report.Harnesses {
			printHarnessEntry(w, h, report.Applied)
		}
	}

	if !report.Config.Enabled {
		fmt.Fprintf(w, "Note: Minga :mcp_server is currently %s (%s).\n", report.Config.MCPServer, report.Config.Path)
		fmt.Fprintf(w, "      Enable it with `set :mcp_server, :read_only` (or `:sessions`) in %s,\n", report.Config.Path)
		fmt.Fprintf(w, "      or launch Minga with `--mcp-server read_only`.\n")
	}
}

func printHarnessEntry(w io.Writer, h setup.HarnessReport, applied bool) {
	statusTag := "not registered"
	if applied {
		switch h.Status {
		case "configured":
			statusTag = "configured"
		case "failed":
			statusTag = "failed"
		case "skipped":
			statusTag = "skipped"
		}
	} else if h.Registered {
		statusTag = fmt.Sprintf("registered (%s)", strings.Join(h.RegisteredScopes, ", "))
	} else if !h.Detected {
		statusTag = "not detected"
	}

	fmt.Fprintf(w, "- %s (%s) [%s]\n", h.Name, h.ID, statusTag)
	if h.Target != "" {
		fmt.Fprintf(w, "  target: %s\n", h.Target)
	}
	if h.Command != "" {
		fmt.Fprintf(w, "  command: %s\n", h.Command)
	}
	if h.Snippet != nil {
		raw, err := json.MarshalIndent(h.Snippet, "  ", "  ")
		if err == nil {
			fmt.Fprintf(w, "  snippet:\n  %s\n", string(raw))
		}
	}
	if h.Error != "" {
		fmt.Fprintf(w, "  error: %s\n", h.Error)
	}
	fmt.Fprintln(w)
}

func printDoctorReport(w io.Writer, report setup.DoctorReport) {
	fmt.Fprintf(w, "Minga MCP Doctor\n\n")

	if report.MingaBin != "" {
		fmt.Fprintf(w, "[ok] minga binary: %s\n", report.MingaBin)
	} else {
		fmt.Fprintf(w, "[warn] minga binary: %s\n", report.MingaBinError)
	}

	cfgState := "[warn]"
	if report.Config.Enabled {
		cfgState = "[ok]"
	}
	fmt.Fprintf(w, "%s config :mcp_server = %s (source: %s, path: %s)\n", cfgState, report.Config.MCPServer, report.Config.Source, report.Config.Path)

	fmt.Fprintf(w, "\nLive instances (%s):\n", report.RuntimeDir)
	if len(report.Instances) == 0 {
		fmt.Fprintf(w, "  (none)\n")
	} else {
		for _, inst := range report.Instances {
			ws := "(no workspace)"
			if inst.WorkspaceRoot != nil && *inst.WorkspaceRoot != "" {
				ws = *inst.WorkspaceRoot
			}
			fmt.Fprintf(w, "  - %s mode=%s platform=%s pid=%d workspace=%s socket=%s\n",
				inst.CoreInstanceID, inst.Mode, inst.Platform, inst.PID, ws, inst.Socket)
		}
	}

	fmt.Fprintf(w, "\nExternal harnesses:\n")
	for _, h := range report.Harnesses {
		detectedLabel := "not detected"
		if h.Detected {
			detectedLabel = "detected"
		}
		regLabel := "not registered"
		if h.Registered {
			regLabel = fmt.Sprintf("registered (%s)", strings.Join(h.RegisteredScopes, ", "))
		}
		fmt.Fprintf(w, "  - %-18s %-14s %s\n", h.Name+" ("+h.ID+")", detectedLabel, regLabel)
	}

	if len(report.Warnings) > 0 {
		fmt.Fprintf(w, "\nNext steps:\n")
		for _, warning := range report.Warnings {
			fmt.Fprintf(w, "  - %s\n", warning)
		}
	}
}

func printUsage(w io.Writer) {
	fmt.Fprint(w, `minga-mcp - stdio MCP bridge and setup tool for Minga

Usage: minga mcp [options]
       minga mcp setup [claude|codex|antigravity|pi|omp|cursor|json ...] [options]
       minga mcp doctor [options]
       minga-mcp [options]

Bridge options:
  --instance <id>       Target a specific core_instance_id
  --descriptor <path>   Target a specific <core_instance_id>.json descriptor file
  --project <path>      Match a running instance by canonical workspace_root
  --runtime-dir <path>  Override the MCP runtime directory
  --strict              Exit nonzero with JSON candidates if target is missing or ambiguous
  -v, --version         Show version
  -h, --help            Show this help message
`)
}

func printSetupUsage(w io.Writer) {
	fmt.Fprint(w, `minga-mcp setup - register Minga's MCP server in external harnesses

Usage: minga mcp setup [claude|codex|antigravity|pi|omp|cursor|json ...] [options]

Options:
  --scope <user|project>  Registration scope (default: user; project for json)
  --apply                 Apply changes (default: dry-run)
  --json                  Emit structured JSON output
  --project <path>        Project directory for project-scoped config
  --minga-bin <path>      Override resolved minga executable path
  --config <path>         Override Minga config.exs path
  -h, --help              Show this help message
`)
}

func printDoctorUsage(w io.Writer) {
	fmt.Fprint(w, `minga-mcp doctor - inspect Minga MCP config, live instances, and harness registrations

Usage: minga mcp doctor [options]

Options:
  --json                  Emit structured JSON output
  --project <path>        Project directory to inspect
  --runtime-dir <path>    Override the MCP runtime directory
  --minga-bin <path>      Override resolved minga executable path
  --config <path>         Override Minga config.exs path
  -h, --help              Show this help message
`)
}
