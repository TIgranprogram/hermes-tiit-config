using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("Hermes TIIT Setup")]
[assembly: AssemblyProduct("Hermes TIIT")]

internal static class Installer
{
    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new SetupWindow());
    }
}

internal sealed class SetupWindow : Form
{
    private static readonly string[] Payload = { "install.ps1", "runtime.ps1", "Launch.ps1", "Uninstall.ps1", "Shortcuts.cs", "DesktopShortcut.ps1", "Hermes-TIIT.ico" };
    private static readonly Stream IconStream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Hermes-TIIT.ico");
    private static readonly Icon ApplicationIcon = IconStream == null ? null : new Icon(IconStream);
    private readonly ProgressBar progress = new ProgressBar { Dock = DockStyle.Fill };
    private readonly TextBox messages = new TextBox
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        ScrollBars = ScrollBars.Vertical
    };
    private readonly Button install = new Button { Text = "Установить", AutoSize = true, Anchor = AnchorStyles.Right };
    private bool running;

    public SetupWindow()
    {
        Text = "Установка Hermes TIIT";
        if (ApplicationIcon != null) Icon = ApplicationIcon;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(620, 365);
        MinimumSize = new Size(510, 300);
        var layout = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 1,
            RowCount = 4,
            Padding = new Padding(16)
        };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 28));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var description = new Label
        {
            Text = "Установщик загружает опубликованную ветку main из GitHub, проверяет Hermes и добавляет ярлыки в меню «Пуск» и на рабочий стол.",
            AutoSize = true,
            MaximumSize = new Size(410, 0),
            Padding = new Padding(0, 0, 0, 10)
        };
        var introduction = new TableLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 2,
            RowCount = 1,
            Dock = DockStyle.Fill,
            Padding = new Padding(0, 0, 0, 6)
        };
        introduction.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 56));
        introduction.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        var logo = new PictureBox
        {
            Size = new Size(48, 48),
            SizeMode = PictureBoxSizeMode.Zoom,
            Image = ApplicationIcon == null ? null : ApplicationIcon.ToBitmap(),
            Margin = new Padding(0, 0, 8, 0)
        };
        introduction.Controls.Add(logo, 0, 0);
        introduction.Controls.Add(description, 1, 0);
        layout.Controls.Add(introduction, 0, 0);
        layout.Controls.Add(progress, 0, 1);
        layout.Controls.Add(messages, 0, 2);
        layout.Controls.Add(install, 0, 3);
        Controls.Add(layout);
        AcceptButton = install;
        install.Click += async (sender, args) =>
        {
            if (install.Text == "Закрыть") { Close(); return; }
            await InstallAsync();
        };
        FormClosing += (sender, args) => { if (running) args.Cancel = true; };
    }

    private async Task InstallAsync()
    {
        running = true;
        install.Enabled = false;
        messages.Clear();
        progress.Value = 0;
        progress.Style = ProgressBarStyle.Marquee;
        var workspace = Path.Combine(Path.GetTempPath(), "Hermes-TIIT-Setup-" + Guid.NewGuid().ToString("N"));
        var logDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Hermes-TIIT-Installer", "logs");
        var logPath = Path.Combine(logDirectory, DateTime.UtcNow.ToString("yyyyMMdd-HHmmss") +
            "-" + Guid.NewGuid().ToString("N") + ".log");
        try
        {
            Directory.CreateDirectory(workspace);
            Directory.CreateDirectory(logDirectory);
            foreach (string item in Payload)
            {
                using (var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream(item))
                using (var file = new FileStream(Path.Combine(workspace, item), FileMode.CreateNew))
                {
                    if (resource == null) throw new InvalidOperationException();
                    resource.CopyTo(file);
                }
            }
            using (var log = new StreamWriter(logPath, false, new UTF8Encoding(false)))
            {
                log.AutoFlush = true;
                var report = new Progress<string>(line => messages.AppendText(line + Environment.NewLine));
                int result = await Task.Run(() => RunBootstrap(workspace, log, report));
                progress.Style = ProgressBarStyle.Continuous;
                progress.Value = result == 0 ? 100 : 0;
                install.Text = result == 0 ? "Закрыть" : "Повторить";
                messages.AppendText("Журнал установки: " + logPath + Environment.NewLine);
                if (result == 0) { Environment.ExitCode = 0; }
                else { Environment.ExitCode = result; }
            }
        }
        catch (Exception)
        {
            progress.Style = ProgressBarStyle.Continuous;
            install.Text = "Повторить";
            messages.AppendText("Не удалось запустить установщик. Проверьте доступ к локальным папкам Windows." + Environment.NewLine);
            Environment.ExitCode = 1;
        }
        finally
        {
            foreach (string item in Payload)
            {
                try { File.Delete(Path.Combine(workspace, item)); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            try { Directory.Delete(workspace); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            running = false;
            install.Enabled = true;
        }
    }

    private static int RunBootstrap(string workspace, TextWriter log, IProgress<string> report)
    {
        string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo
        {
            FileName = shell,
            Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" +
                Path.Combine(workspace, "install.ps1") + "\"",
            WorkingDirectory = workspace,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false)
        };
        using (var process = new Process { StartInfo = start })
        {
            // The bootstrap emits controlled status records. Never persist raw child-process output.
            bool receivedStatus = false;
            DataReceivedEventHandler print = (sender, args) =>
            {
                const string prefix = "TIIT-INSTALL ";
                if (args.Data == null || !args.Data.StartsWith(prefix, StringComparison.Ordinal)) return;
                string line = args.Data.Substring(prefix.Length);
                lock (log)
                {
                    receivedStatus = true;
                    log.WriteLine(line);
                }
                report.Report(line);
            };
            process.OutputDataReceived += print;
            process.ErrorDataReceived += print;
            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
            process.WaitForExit();
            int exitCode = process.ExitCode;
            if (!receivedStatus)
            {
                string message = "Не удалось начать подготовку. Повторите запуск с актуальной сборкой установщика.";
                log.WriteLine(message);
                report.Report(message);
                if (exitCode == 0) exitCode = 1;
            }
            string result = "Код завершения установки: " + exitCode;
            log.WriteLine(result);
            report.Report(result);
            return exitCode;
        }
    }
}
