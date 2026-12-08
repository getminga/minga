package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"

	"github.com/getminga/minga/go/mcp/internal/bridge"
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, in io.Reader, out io.Writer, errOut io.Writer) int {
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

func printUsage(w io.Writer) {
	fmt.Fprint(w, `minga-mcp - stdio MCP bridge for running Minga instances

Usage: minga mcp [options]
       minga-mcp [options]

Options:
  --instance <id>       Target a specific core_instance_id
  --descriptor <path>   Target a specific <core_instance_id>.json descriptor file
  --project <path>      Match a running instance by canonical workspace_root
  --runtime-dir <path>  Override the MCP runtime directory
  --strict              Exit nonzero with JSON candidates if target is missing or ambiguous
  -v, --version         Show version
  -h, --help            Show this help message
`)
}
