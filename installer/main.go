// F1-Collector-Setup.exe - puts the F1 telemetry collector on a game PC in one go.
//
// Double-click it (as the normal Windows user, NOT "Run as administrator"). Safe to run again: every step
// checks first and only does what is missing. It
//  1. unpacks the collector (the files of this repository, packed inside the .exe) into a folder
//     (the folder the .exe is in when that already holds start.bat, otherwise %USERPROFILE%\F1-telemetry-relay;
//     data\, .venv\ and config\drivers.json are never touched)
//  2. installs Python 3.12 from python.org when there is no Python 3.10+ (winget as a fall-back)
//  3. makes the Python environment (.venv) and installs the packages
//  4. puts shortcuts on the desktop: F1 Collector, F1 Collector TEST, F1 Tools, F1 Rig setup
//  5. runs setup-rig.bat: Educloud VPN + database test (Windows asks for administrator rights there),
//     and starts the collector if you choose so. When Windows needs a restart for the VPN, setup-rig.bat
//     starts again by itself after the restart.
//
// Build: installer/build.sh (packs the repository into payload.zip and cross-compiles for Windows).
package main

import (
	"archive/zip"
	"bufio"
	"bytes"
	_ "embed"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

//go:embed payload.zip
var payload []byte

//go:embed version.txt
var version string

const (
	pythonURL     = "https://www.python.org/ftp/python/3.12.10/python-3.12.10-amd64.exe"
	pythonWinget  = "Python.Python.3.12"
	defaultFolder = "F1-telemetry-relay"
	runOnceName   = "F1 rig setup (after restart)"
)

// Never overwritten: made by the computer itself
var keep = []string{"data/", ".venv/", "config/drivers.json", ".git/"}

var in = bufio.NewReader(os.Stdin)

func say(s string)  { fmt.Printf("\n== %s\n", s) }
func ok(s string)   { fmt.Printf("   [OK] %s\n", s) }
func warn(s string) { fmt.Printf("   [!]  %s\n", s) }
func bad(s string)  { fmt.Printf("   [X]  %s\n", s) }

func pause() {
	fmt.Print("\nPress Enter to close")
	in.ReadString('\n')
}

func ask(q string) bool {
	fmt.Printf("   %s (y/n): ", q)
	a, _ := in.ReadString('\n')
	return strings.EqualFold(strings.TrimSpace(a), "y")
}

func fail(s string) {
	bad(s)
	fmt.Println("        Send a photo of this window to the infra team.")
	pause()
	os.Exit(1)
}

func main() {
	fmt.Printf("F1 telemetry collector - setup for the game PC (version %s)\n", strings.TrimSpace(version))

	dir := installFolder()
	say("1/5  Collector files")
	fmt.Printf("   Folder: %s\n", dir)
	n, err := unpack(dir)
	if err != nil {
		fail(fmt.Sprintf("Could not write the files: %v\n        Is the collector still running? Close its windows and try again.", err))
	}
	ok(fmt.Sprintf("%d files up to date (data, .venv and driver list kept)", n))

	say("2/5  Python")
	py := findPython()
	if py == "" {
		py = installPython()
	}
	ok("Python: " + py)

	say("3/5  Python environment and packages")
	venv(dir, py)

	say("4/5  Desktop shortcuts")
	shortcuts(dir)

	say("5/5  Educloud VPN and database test (setup-rig.bat)")
	restartPending := !vpnRegistryReady()
	if restartPending {
		// setup-rig sets two Windows settings that need a restart; afterwards it has to run again.
		setRunOnce(dir)
	}
	fmt.Println("   A blue window opens; Windows asks for administrator rights there: click Yes.")
	cmd := exec.Command("cmd", "/c", filepath.Join(dir, "setup-rig.bat"))
	cmd.Dir = dir
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.Env = os.Environ()
	runErr := cmd.Run()
	if restartPending && vpnRegistryReady() {
		fmt.Println()
		warn("Windows needs a restart for the VPN settings. After the restart the rig setup starts by itself")
		fmt.Println("        (or double-click 'F1 Rig setup' on the desktop).")
	} else {
		clearRunOnce()
	}
	if runErr != nil {
		warn("setup-rig.bat stopped early. Double-click 'F1 Rig setup' on the desktop to try again.")
	}

	fmt.Println()
	fmt.Println("Done. From now on: double-click 'F1 Collector' on the desktop.")
	fmt.Println("In F1 22: Settings > Telemetry Settings: UDP Telemetry On, Broadcast Off, IP 127.0.0.1,")
	fmt.Println("port 20777, send rate 20 Hz or higher, format 2022.")
	pause()
}

// The folder the .exe is in when it is already a collector folder, otherwise %USERPROFILE%\F1-telemetry-relay
func installFolder() string {
	if exe, err := os.Executable(); err == nil {
		d := filepath.Dir(exe)
		if _, err := os.Stat(filepath.Join(d, "start.bat")); err == nil {
			return d
		}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		fail("No user folder found")
	}
	return filepath.Join(home, defaultFolder)
}

func kept(name string) bool {
	for _, k := range keep {
		if name == k || (strings.HasSuffix(k, "/") && strings.HasPrefix(name, k)) {
			return true
		}
	}
	return false
}

func unpack(dir string) (int, error) {
	zr, err := zip.NewReader(bytes.NewReader(payload), int64(len(payload)))
	if err != nil {
		return 0, err
	}
	n := 0
	for _, f := range zr.File {
		name := strings.TrimPrefix(f.Name, "./")
		if kept(name) || strings.Contains(name, "..") {
			continue
		}
		dst := filepath.Join(dir, filepath.FromSlash(name))
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(dst, 0o755); err != nil {
				return n, err
			}
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return n, err
		}
		data, err := io.ReadAll(rc)
		rc.Close()
		if err != nil {
			return n, err
		}
		if old, err := os.ReadFile(dst); err == nil && bytes.Equal(old, data) {
			n++
			continue
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return n, err
		}
		if err := os.WriteFile(dst, data, 0o644); err != nil {
			return n, err
		}
		n++
	}
	return n, nil
}

// ---------------------------------------------------------------------------------------------- Python

func pythonOK(exe string) bool {
	c := exec.Command(exe, "-c", "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)")
	return c.Run() == nil
}

// Puts a folder in front of PATH for this program and everything it starts (start.bat included), so a
// Python that was just installed works without logging out first.
func prependPath(dirs ...string) {
	os.Setenv("PATH", strings.Join(dirs, ";")+";"+os.Getenv("PATH"))
}

func findPython() string {
	// "python" on PATH (the Microsoft Store placeholder fails the version test)
	if p, err := exec.LookPath("python"); err == nil && pythonOK(p) {
		return p
	}
	// Installed but not on PATH yet (for example installed by an earlier run of this setup)
	local := os.Getenv("LOCALAPPDATA")
	for _, base := range []string{filepath.Join(local, "Programs", "Python"), os.Getenv("ProgramFiles")} {
		for _, v := range []string{"Python314", "Python313", "Python312", "Python311", "Python310"} {
			p := filepath.Join(base, v, "python.exe")
			if _, err := os.Stat(p); err == nil && pythonOK(p) {
				prependPath(filepath.Dir(p), filepath.Join(filepath.Dir(p), "Scripts"))
				return p
			}
		}
	}
	return ""
}

func installPython() string {
	fmt.Println("   No Python 3.10 or newer on this computer: installing Python 3.12 (only for this Windows user).")
	tmp := filepath.Join(os.TempDir(), "python-3.12.10-amd64.exe")
	if err := download(pythonURL, tmp); err != nil {
		warn(fmt.Sprintf("Download from python.org failed (%v); trying winget.", err))
		c := exec.Command("winget", "install", "-e", "--id", pythonWinget, "--scope", "user",
			"--accept-package-agreements", "--accept-source-agreements")
		c.Stdout, c.Stderr = os.Stdout, os.Stderr
		if err := c.Run(); err != nil {
			fail("Python could not be installed. Install Python 3.12 from python.org by hand, then run this again.")
		}
	} else {
		fmt.Println("   Installing (about a minute, no windows)...")
		c := exec.Command(tmp, "/quiet", "InstallAllUsers=0", "PrependPath=1", "Include_launcher=1",
			"Include_test=0", "Include_doc=0")
		if err := c.Run(); err != nil {
			fail(fmt.Sprintf("The Python installer stopped with an error: %v", err))
		}
		os.Remove(tmp)
	}
	if p := findPython(); p != "" {
		return p
	}
	fail("Python was installed but cannot be found. Log out of Windows and in again, then run this again.")
	return ""
}

func download(url, dst string) error {
	client := &http.Client{Timeout: 10 * time.Minute}
	resp, err := client.Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	f, err := os.Create(dst)
	if err != nil {
		return err
	}
	pr := &progress{r: resp.Body, total: resp.ContentLength}
	_, err = io.Copy(f, pr)
	f.Close()
	fmt.Println()
	if err != nil {
		os.Remove(dst)
		return err
	}
	return nil
}

type progress struct {
	r         io.Reader
	total, n  int64
	lastShown int64
}

func (p *progress) Read(b []byte) (int, error) {
	k, err := p.r.Read(b)
	p.n += int64(k)
	if p.n-p.lastShown > 1<<20 || err == io.EOF {
		p.lastShown = p.n
		if p.total > 0 {
			fmt.Printf("\r   Downloading Python: %d / %d MB", p.n>>20, p.total>>20)
		} else {
			fmt.Printf("\r   Downloading Python: %d MB", p.n>>20)
		}
	}
	return k, err
}

// ---------------------------------------------------------------------------------------------- .venv

func venv(dir, py string) {
	vpy := filepath.Join(dir, ".venv", "Scripts", "python.exe")
	if _, err := os.Stat(vpy); err != nil || exec.Command(vpy, "-c", "import sys").Run() != nil {
		os.RemoveAll(filepath.Join(dir, ".venv"))
		fmt.Println("   Making the Python environment (takes a minute)...")
		c := exec.Command(py, "-m", "venv", filepath.Join(dir, ".venv"))
		c.Stdout, c.Stderr = os.Stdout, os.Stderr
		if err := c.Run(); err != nil {
			fail("Could not make the Python environment (.venv).")
		}
		run(dir, vpy, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--upgrade", "pip")
	}
	fmt.Println("   Installing the packages (aiohttp, psycopg2, keyring)...")
	if err := run(dir, vpy, "-m", "pip", "install", "--quiet", "--disable-pip-version-check",
		"-r", filepath.Join(dir, "requirements.txt")); err != nil {
		fail("Installing the packages failed. Check the internet connection and run this again.")
	}
	ok("Packages installed")
}

func run(dir, exe string, args ...string) error {
	c := exec.Command(exe, args...)
	c.Dir = dir
	c.Stdout, c.Stderr = os.Stdout, os.Stderr
	return c.Run()
}

// ---------------------------------------------------------------------------------------------- Windows

func powershell(script string) ([]byte, error) {
	return exec.Command("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script).CombinedOutput()
}

func psQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

func shortcuts(dir string) {
	type lnk struct{ name, target, args, desc string }
	list := []lnk{
		{"F1 Collector", "start.bat", "", "Connects the VPN and starts the F1 telemetry collector"},
		{"F1 Collector TEST", "start.bat", "test", "Test the chain without the game (driver TEST)"},
		{"F1 Tools", "tools.bat", "", "Database, exports, login, GitHub sync"},
		{"F1 Rig setup", "setup-rig.bat", "", "Educloud VPN + database test (again)"},
	}
	var sb strings.Builder
	sb.WriteString("$d=[Environment]::GetFolderPath('Desktop'); $w=New-Object -ComObject WScript.Shell;")
	for _, l := range list {
		fmt.Fprintf(&sb, "$s=$w.CreateShortcut((Join-Path $d %s)); $s.TargetPath=%s; $s.Arguments=%s;"+
			" $s.WorkingDirectory=%s; $s.Description=%s; $s.IconLocation='imageres.dll,95'; $s.Save();",
			psQuote(l.name+".lnk"), psQuote(filepath.Join(dir, l.target)), psQuote(l.args), psQuote(dir), psQuote(l.desc))
	}
	if out, err := powershell(sb.String()); err != nil {
		warn(fmt.Sprintf("Shortcuts could not be made (%v): %s", err, strings.TrimSpace(string(out))))
		fmt.Printf("        Use start.bat in %s instead.\n", dir)
		return
	}
	ok("F1 Collector, F1 Collector TEST, F1 Tools, F1 Rig setup")
}

// Both Windows settings setup-rig.ps1 needs for the Educloud VPN (reading them needs no administrator rights)
func vpnRegistryReady() bool {
	out, err := powershell(`$a=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\PolicyAgent' -ErrorAction SilentlyContinue).AssumeUDPEncapsulationContextOnSendRule;` +
		`$b=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\RasMan\Parameters' -ErrorAction SilentlyContinue).NegotiateDH2048_AES256;` +
		`if ($a -eq 2 -and $b -eq 1) {'yes'} else {'no'}`)
	return err == nil && strings.TrimSpace(string(out)) == "yes"
}

func setRunOnce(dir string) {
	cmdline := `cmd /c "` + filepath.Join(dir, "setup-rig.bat") + `"`
	exec.Command("reg", "add", `HKCU\Software\Microsoft\Windows\CurrentVersion\RunOnce`,
		"/v", runOnceName, "/t", "REG_SZ", "/d", cmdline, "/f").Run()
}

func clearRunOnce() {
	exec.Command("reg", "delete", `HKCU\Software\Microsoft\Windows\CurrentVersion\RunOnce`,
		"/v", runOnceName, "/f").Run()
}
