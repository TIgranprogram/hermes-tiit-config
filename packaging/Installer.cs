using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("Hermes TIIT Setup")]
[assembly: AssemblyProduct("Hermes TIIT")]

internal static class Installer
{
    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [STAThread]
    private static void Main()
    {
        SetProcessDPIAware();
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new SetupWindow());
    }
}

internal sealed class SetupWindow : Form
{
    private static readonly string[] Payload = { "install.ps1", "runtime.ps1", "Launch.ps1", "Uninstall.ps1", "Shortcuts.cs", "DesktopShortcut.ps1", "Hermes-TIIT.ico" };
    private static readonly Stream IconStream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Hermes-TIIT.ico");
    private static readonly Icon ApplicationIcon = IconStream == null ? null : new Icon(IconStream, 32, 32);
    private readonly ProgressBar progress = new ProgressBar { Dock = DockStyle.Top, Height = 14 };
    private readonly TextBox messages = new TextBox
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        ScrollBars = ScrollBars.Vertical
    };
    private readonly Button install = new Button { Text = "Установить", AutoSize = true, MinimumSize = new Size(100, 28) };
    private readonly Button back = new Button { Text = "Назад", AutoSize = true, MinimumSize = new Size(90, 28) };
    private readonly Button cancel = new Button { Text = "Отмена", AutoSize = true, MinimumSize = new Size(90, 28) };
    private readonly Label heading = new Label { AutoSize = true, Font = new Font("Segoe UI", 18), Margin = new Padding(0, 0, 0, 4) };
    private readonly TextBox description = new TextBox
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        BorderStyle = BorderStyle.None,
        BackColor = SystemColors.Control,
        TabStop = false
    };
    private readonly TextBox modeDetails = new TextBox
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        BackColor = SystemColors.Window,
        TabStop = false,
        ScrollBars = ScrollBars.Vertical
    };
    private readonly TextBox confirmation = new TextBox
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        BackColor = SystemColors.Window,
        TabStop = false,
        ScrollBars = ScrollBars.Vertical,
        Margin = new Padding(3)
    };
    private readonly CheckBox acknowledgeRemoval = new CheckBox
    {
        Text = "Я понимаю, что локальные данные будут удалены из активного профиля tiit.",
        AutoSize = true,
        Margin = new Padding(3, 10, 3, 3)
    };
    private readonly LinkLabel openLog = new LinkLabel { Text = "Открыть журнал", AutoSize = true, Dock = DockStyle.Left };
    private readonly RadioButton update = new RadioButton { Text = "Проверить и установить обновления", AutoSize = true };
    private readonly RadioButton repair = new RadioButton { Text = "Переустановить с сохранением данных", AutoSize = true };
    private readonly RadioButton clean = new RadioButton { Text = "Чистая установка", AutoSize = true };
    private readonly RadioButton remove = new RadioButton { Text = "Удалить Hermes TIIT", AutoSize = true };
    private readonly RadioButton resumeSync = new RadioButton { Text = "Возобновить синхронизацию", AutoSize = true };
    private readonly Panel content = new Panel { Dock = DockStyle.Fill, Margin = new Padding(0) };
    private readonly TableLayoutPanel options = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1 };
    private readonly TableLayoutPanel confirmationPage = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 2 };
    private readonly TableLayoutPanel activity = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1 };
    private enum Page { Welcome, Confirm, Running, Failed, Complete }
    private enum Mode { Install, Update, Repair, Clean, Remove, ResumeSync }
    private Page page;
    private Page pageBeforeConfirmation;
    private Mode currentMode;
    private bool maintenance;
    private bool syncPaused;
    private string lastLog;

    public SetupWindow()
    {
        Text = "Установка Hermes TIIT";
        if (ApplicationIcon != null) Icon = ApplicationIcon;
        StartPosition = FormStartPosition.CenterScreen;
        Font = new Font("Segoe UI", 9);
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(680, 505);
        MinimumSize = new Size(630, 510);
        var layout = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 1,
            RowCount = 3,
            Padding = new Padding(20)
        };
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var introduction = new TableLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 2,
            RowCount = 1,
            Dock = DockStyle.Fill,
            Padding = new Padding(0, 0, 0, 12)
        };
        introduction.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 64));
        introduction.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        var logo = new PictureBox
        {
            Size = new Size(48, 48),
            SizeMode = PictureBoxSizeMode.Zoom,
            Image = LoadLogo(),
            Margin = new Padding(0, 0, 12, 0)
        };
        logo.Disposed += (sender, args) => { if (logo.Image != null) logo.Image.Dispose(); };
        introduction.Controls.Add(logo, 0, 0);
        introduction.Controls.Add(heading, 1, 0);

        options.RowCount = 7;
        options.RowStyles.Add(new RowStyle(SizeType.Absolute, 84));
        foreach (RadioButton choice in new[] { update, repair, clean, remove, resumeSync })
        {
            options.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            choice.CheckedChanged += (sender, args) =>
            {
                if (choice.Checked && page == Page.Welcome) UpdateMode();
            };
        }
        options.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        modeDetails.Margin = new Padding(3, 10, 3, 3);
        options.Controls.Add(description, 0, 0);
        options.Controls.Add(update, 0, 1);
        options.Controls.Add(repair, 0, 2);
        options.Controls.Add(clean, 0, 3);
        options.Controls.Add(remove, 0, 4);
        options.Controls.Add(resumeSync, 0, 5);
        options.Controls.Add(modeDetails, 0, 6);

        activity.RowCount = 3;
        activity.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        activity.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        activity.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        progress.Margin = new Padding(0, 0, 0, 10);
        messages.Margin = new Padding(0);
        openLog.Margin = new Padding(0, 8, 0, 0);
        activity.Controls.Add(progress, 0, 0);
        activity.Controls.Add(messages, 0, 1);
        activity.Controls.Add(openLog, 0, 2);
        confirmationPage.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        confirmationPage.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        confirmationPage.Controls.Add(confirmation, 0, 0);
        confirmationPage.Controls.Add(acknowledgeRemoval, 0, 1);
        acknowledgeRemoval.CheckedChanged += (sender, args) =>
        {
            if (page == Page.Confirm) install.Enabled = acknowledgeRemoval.Checked;
        };
        content.Controls.Add(activity);
        content.Controls.Add(options);
        content.Controls.Add(confirmationPage);

        var navigation = new FlowLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            FlowDirection = FlowDirection.RightToLeft,
            Dock = DockStyle.Fill,
            WrapContents = false,
            Padding = new Padding(0, 12, 0, 0)
        };
        navigation.Controls.Add(cancel);
        navigation.Controls.Add(install);
        navigation.Controls.Add(back);
        layout.Controls.Add(introduction, 0, 0);
        layout.Controls.Add(content, 0, 1);
        layout.Controls.Add(navigation, 0, 2);
        Controls.Add(layout);
        AcceptButton = install;
        CancelButton = cancel;
        install.Click += async (sender, args) =>
        {
            if (page == Page.Complete) { Close(); return; }
            if (page == Page.Confirm)
            {
                if (acknowledgeRemoval.Checked) await InstallAsync(currentMode);
                return;
            }
            if (page != Page.Welcome && page != Page.Failed) return;
            if (currentMode == Mode.Clean || currentMode == Mode.Remove)
            {
                pageBeforeConfirmation = page;
                ShowPage(Page.Confirm);
                return;
            }
            await InstallAsync(currentMode);
        };
        back.Click += (sender, args) => ShowPage(Page.Welcome);
        cancel.Click += (sender, args) =>
        {
            if (page == Page.Confirm) ShowPage(pageBeforeConfirmation);
            else Close();
        };
        openLog.LinkClicked += (sender, args) =>
        {
            if (lastLog == null) return;
            try { Process.Start(new ProcessStartInfo(lastLog) { UseShellExecute = true }); }
            catch (Exception error) { messages.AppendText(Environment.NewLine + Diagnostic("Открытие журнала", error)); }
        };
        FormClosing += (sender, args) => { if (page == Page.Running) args.Cancel = true; };
        Shown += (sender, args) => install.Select();
        try { DetectInstallation(); }
        catch (Exception error)
        {
            if (!IsFolderError(error)) throw;
            description.Text = Diagnostic("Определение расположения Hermes TIIT", error);
        }
        ShowPage(Page.Welcome);
    }

    private void DetectInstallation()
    {
        string local = LocalDataDirectory();
        string location = Path.Combine(local, "Programs", "Hermes-TIIT");
        string home = Environment.GetEnvironmentVariable("HERMES_HOME");
        if (string.IsNullOrWhiteSpace(home)) home = Path.Combine(local, "hermes");
        string profile = Path.Combine(home, "profiles", "tiit");
        bool installed = File.Exists(Path.Combine(location, "install-owner"));
        bool hasProfile = Directory.Exists(profile);
        maintenance = installed || hasProfile;
        syncPaused = maintenance && File.Exists(Path.Combine(local,
            @"Hermes-TIIT-Panel\experience\disabled-hooks\sync-disabled-after-clean-install.txt"));
        string found = installed ? "Обнаружена установка Hermes TIIT." :
            hasProfile ? "Обнаружен профиль tiit." : "Будет установлена программа Hermes TIIT.";
        description.Text = found + Environment.NewLine + "Папка программы  " + location +
            (maintenance ? Environment.NewLine + "Папка профиля  " + profile : "");
        if (maintenance) update.Checked = true;
    }

    private void ShowPage(Page next)
    {
        page = next;
        bool welcome = page == Page.Welcome;
        bool confirm = page == Page.Confirm;
        options.Visible = welcome;
        confirmationPage.Visible = confirm;
        activity.Visible = !welcome && !confirm;
        progress.Visible = page == Page.Running;
        update.Visible = welcome && maintenance;
        repair.Visible = welcome && maintenance;
        clean.Visible = welcome && maintenance;
        remove.Visible = welcome && maintenance;
        resumeSync.Visible = welcome && syncPaused;
        install.Visible = page != Page.Running;
        if (confirm) acknowledgeRemoval.Checked = false;
        install.Enabled = !confirm;
        back.Visible = page == Page.Failed;
        cancel.Visible = welcome || confirm || page == Page.Failed;
        AcceptButton = confirm ? cancel : install;
        openLog.Visible = lastLog != null && (page == Page.Failed || page == Page.Complete);
        switch (page)
        {
            case Page.Welcome:
                heading.Text = maintenance ? "Обслуживание Hermes TIIT" : "Установка Hermes TIIT";
                UpdateMode();
                break;
            case Page.Confirm:
                heading.Text = currentMode == Mode.Clean ? "Подтвердите чистую установку" : "Подтвердите удаление Hermes TIIT";
                confirmation.Text = ResetDetails(currentMode) + Environment.NewLine + Environment.NewLine +
                    "Нажмите «Отмена», чтобы вернуться без запуска операции.";
                install.Text = currentMode == Mode.Clean ? "Подтвердить чистую установку" : "Подтвердить удаление";
                cancel.Select();
                break;
            case Page.Running:
                switch (currentMode)
                {
                    case Mode.Update: heading.Text = "Обновление Hermes TIIT"; break;
                    case Mode.Repair: heading.Text = "Восстановление Hermes TIIT"; break;
                    case Mode.Clean: heading.Text = "Чистая установка Hermes TIIT"; break;
                    case Mode.Remove: heading.Text = "Удаление Hermes TIIT"; break;
                    case Mode.ResumeSync: heading.Text = "Возобновление синхронизации"; break;
                    default: heading.Text = "Установка Hermes TIIT"; break;
                }
                break;
            case Page.Failed:
                heading.Text = "Работа мастера прервана";
                install.Text = "Повторить";
                break;
            case Page.Complete:
                heading.Text = "Готово";
                install.Text = "Закрыть";
                break;
        }
    }

    private void UpdateMode()
    {
        const string personalData = "Настройки, аккаунты, история, проекты и личные навыки сохраняются.";
        currentMode = !maintenance ? Mode.Install : repair.Checked ? Mode.Repair :
            clean.Checked ? Mode.Clean : remove.Checked ? Mode.Remove :
            resumeSync.Checked ? Mode.ResumeSync : Mode.Update;
        switch (currentMode)
        {
            case Mode.Update:
                install.Text = "Обновить Hermes TIIT";
                modeDetails.Text = "Мастер проверит доступную версию и установит обновление." + Environment.NewLine + personalData;
                break;
            case Mode.Repair:
                install.Text = "Переустановить Hermes TIIT";
                modeDetails.Text = "Мастер заново применит файлы профиля, даже если версия актуальна." + Environment.NewLine + personalData;
                break;
            case Mode.Clean:
                install.Text = "Продолжить к подтверждению";
                modeDetails.Text = "Мастер сохранит локальную копию и создаст профиль tiit заново. " +
                    "Синхронизация личного опыта с GitHub будет приостановлена.";
                break;
            case Mode.Remove:
                install.Text = "Продолжить к подтверждению";
                modeDetails.Text = "Мастер сохранит локальную копию, затем удалит Hermes TIIT и активный профиль tiit. " +
                    "Файлы проектов сохранятся.";
                break;
            case Mode.ResumeSync:
                install.Text = "Возобновить синхронизацию";
                modeDetails.Text = "Мастер разрешит синхронизацию профиля tiit. При следующей синхронизации " +
                    "личный опыт из приватного репозитория GitHub может вернуться.";
                break;
            default:
                install.Text = "Установить Hermes TIIT";
                modeDetails.Text = "Мастер добавит ярлыки в меню «Пуск» и на рабочий стол." + Environment.NewLine + personalData;
                break;
        }
    }

    private static string ResetDetails(Mode mode)
    {
        return "Мастер создаст и проверит локальную резервную копию и покажет её путь в журнале." +
            Environment.NewLine +
            "Из активных папок будут убраны профиль tiit (включая его авторизацию, историю и личные навыки), " +
            "список проектов и локальные данные синхронизации." + Environment.NewLine +
            (mode == Mode.Clean
                ? "Будет создан новый профиль tiit. Для личных подключений может потребоваться повторный вход. " +
                  "Общие входы Hermes сохранятся. " +
                  "Синхронизация личного опыта с GitHub останется на паузе, пока вы её не возобновите."
                : "Будут удалены ярлыки, регистрация в Windows и файлы установки Hermes TIIT.") +
            Environment.NewLine +
            "Файлы проектов, другие профили, общая среда Hermes и данные на GitHub сохранятся.";
    }

    private static Bitmap LoadLogo()
    {
        using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Hermes-TIIT.ico"))
        {
            if (stream == null) return null;
            using (var reader = new BinaryReader(stream))
            {
                // The bundled ICO contains PNG frames. Decode the 48px artwork directly.
                stream.Position = 4;
                int count = reader.ReadUInt16();
                for (int i = 0; i < count; i++)
                {
                    stream.Position = 6 + i * 16;
                    int width = reader.ReadByte();
                    int height = reader.ReadByte();
                    if (width != 48 || height != 48) continue;
                    stream.Position += 6;
                    int length = reader.ReadInt32();
                    stream.Position = reader.ReadUInt32();
                    using (var frame = new MemoryStream(reader.ReadBytes(length)))
                    using (var image = Image.FromStream(frame))
                    {
                        return new Bitmap(image);
                    }
                }
            }
        }
        return null;
    }

    private static string LocalDataDirectory()
    {
        string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
        if (string.IsNullOrWhiteSpace(local)) local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (string.IsNullOrEmpty(local)) throw new DirectoryNotFoundException();
        return local;
    }

    private static string LocalInstallerDirectory()
    {
        return Path.Combine(LocalDataDirectory(), "Hermes-TIIT-Installer");
    }

    private static string Diagnostic(string stage, Exception error)
    {
        var native = error as Win32Exception;
        string code = native == null ? "0x" + error.HResult.ToString("X8") : native.NativeErrorCode.ToString();
        return stage + ". Код ошибки: " + code;
    }

    private static void Extract(string root, ref string workspace, ref string stage)
    {
        string candidate = Path.Combine(root, "Hermes-TIIT-Setup-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(candidate);
        workspace = candidate;
        stage = "Распаковка установщика";
        foreach (string item in Payload)
        {
            using (var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream(item))
            {
                if (resource == null) throw new InvalidOperationException();
                using (var file = new FileStream(Path.Combine(workspace, item), FileMode.CreateNew))
                    resource.CopyTo(file);
            }
        }
    }

    private static bool IsFolderError(Exception error)
    {
        return error is IOException || error is UnauthorizedAccessException ||
            error is System.Security.SecurityException || error is ArgumentException || error is NotSupportedException;
    }

    private static void CleanWorkspace(string workspace, Action<string> write)
    {
        if (workspace == null) return;
        try
        {
            Directory.Delete(workspace, true);
        }
        catch (DirectoryNotFoundException) { }
        catch (Exception error)
        {
            write(Diagnostic("Очистка временной папки", error));
        }
    }

    private async Task InstallAsync(Mode mode)
    {
        lastLog = null;
        messages.Clear();
        progress.Style = ProgressBarStyle.Marquee;
        ShowPage(Page.Running);
        string workspace = null;
        string stage = "Подготовка временной папки TEMP";
        bool usingFallback = false;
        int result = 1;
        var report = new Progress<string>(line => messages.AppendText(line + Environment.NewLine));
        var log = new SetupLog(report);
        try
        {
            log.Open();
            try
            {
                Extract(Path.GetTempPath(), ref workspace, ref stage);
            }
            catch (Exception error)
            {
                if (!IsFolderError(error)) throw;
                log.Write(Diagnostic(stage, error));
                CleanWorkspace(workspace, log.Write);
                workspace = null;
                stage = "Подготовка резервной временной папки LocalAppData";
                Extract(LocalInstallerDirectory(), ref workspace, ref stage);
                usingFallback = true;
                log.Write("Используется резервная временная папка LocalAppData.");
            }
            log.Write("Распаковка установщика завершена.");
            stage = "Запуск Windows PowerShell";
            log.Write(stage + ".");
            result = await Task.Run(() => RunBootstrap(workspace, mode, usingFallback, log.Write));
        }
        catch (Exception error)
        {
            log.Write(Diagnostic(stage, error));
        }
        finally
        {
            CleanWorkspace(workspace, log.Write);
            if (result != 0)
                log.Write("Устраните причину сбоя и нажмите «Повторить». Чтобы изменить выбранное действие, нажмите «Назад».");
            lastLog = log.Close();
            Environment.ExitCode = result;
            ShowPage(result == 0 ? Page.Complete : Page.Failed);
        }
    }

    private sealed class SetupLog
    {
        private readonly IProgress<string> report;
        private StreamWriter writer;
        private string path;

        public SetupLog(IProgress<string> report)
        {
            this.report = report;
        }

        public void Open()
        {
            try
            {
                string directory = Path.Combine(LocalInstallerDirectory(), "logs");
                Directory.CreateDirectory(directory);
                path = Path.Combine(directory, DateTime.UtcNow.ToString("yyyyMMdd-HHmmss") +
                    "-" + Guid.NewGuid().ToString("N") + ".log");
                writer = new StreamWriter(path, false, new UTF8Encoding(false));
                writer.AutoFlush = true;
            }
            catch (Exception error)
            {
                Disable("Открытие журнала установки", error);
            }
        }

        public void Write(string line)
        {
            report.Report(line);
            if (writer == null) return;
            try { writer.WriteLine(line); }
            catch (Exception error) { Disable("Запись журнала установки", error); }
        }

        public string Close()
        {
            if (writer == null) return null;
            try
            {
                writer.Dispose();
                writer = null;
                return path;
            }
            catch (Exception error)
            {
                Disable("Закрытие журнала установки", error);
                return null;
            }
        }

        private void Disable(string stage, Exception error)
        {
            report.Report(Diagnostic(stage, error));
            if (writer == null) return;
            try { writer.Dispose(); }
            catch (Exception) { }
            writer = null;
        }
    }

    private static int RunBootstrap(string workspace, Mode mode, bool usingFallback, Action<string> write)
    {
        string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        string modeArguments = "";
        switch (mode)
        {
            case Mode.Repair: modeArguments = " -Repair"; break;
            case Mode.Clean: modeArguments = " -CleanInstall -ConfirmDataRemoval"; break;
            case Mode.Remove: modeArguments = " -RemoveTiit -ConfirmDataRemoval"; break;
            case Mode.ResumeSync: modeArguments = " -ResumeSync"; break;
        }
        var start = new ProcessStartInfo
        {
            FileName = shell,
            Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" +
                Path.Combine(workspace, "install.ps1") + "\"" + modeArguments,
            WorkingDirectory = workspace,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false)
        };
        if (usingFallback)
        {
            start.EnvironmentVariables["TEMP"] = workspace;
            start.EnvironmentVariables["TMP"] = workspace;
        }
        using (var process = new Process { StartInfo = start })
        {
            // The bootstrap emits controlled status records. Never persist raw child-process output.
            bool receivedStatus = false;
            var statusLock = new object();
            DataReceivedEventHandler print = (sender, args) =>
            {
                const string prefix = "TIIT-INSTALL ";
                if (args.Data == null || !args.Data.StartsWith(prefix, StringComparison.Ordinal)) return;
                string line = args.Data.Substring(prefix.Length);
                lock (statusLock)
                {
                    receivedStatus = true;
                    write(line);
                }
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
                write("Windows PowerShell не сообщил о начале установки.");
                if (exitCode == 0) exitCode = 1;
            }
            write("Код завершения установки: " + exitCode);
            return exitCode;
        }
    }
}
