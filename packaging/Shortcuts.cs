using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;

namespace HermesTiit
{
    // The W interface and IPersistFile both receive UTF-16 strings.
    public static class WindowsShortcuts
    {
        private static readonly Guid ShellLinkClass = new Guid("00021401-0000-0000-C000-000000000046");

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint GetLongPathNameW(string path, StringBuilder longPath, uint capacity);

        public static string ExpandShortPath(string path)
        {
            var buffer = new StringBuilder(32768);
            uint length = GetLongPathNameW(path, buffer, (uint)buffer.Capacity);
            return length != 0 && length < buffer.Capacity ? buffer.ToString() : path;
        }

        public sealed class Shortcut
        {
            public string TargetPath { get; internal set; }
            public string Arguments { get; internal set; }
            public string WorkingDirectory { get; internal set; }
            public string Description { get; internal set; }
            public string IconPath { get; internal set; }
            public int IconIndex { get; internal set; }
        }

        public static Shortcut Read(string path)
        {
            object instance = Activator.CreateInstance(Type.GetTypeFromCLSID(ShellLinkClass, true));
            try
            {
                ((IPersistFile)instance).Load(path, 0);
                var link = (IShellLinkW)instance;
                var target = new StringBuilder(32768);
                var arguments = new StringBuilder(32768);
                var directory = new StringBuilder(32768);
                var description = new StringBuilder(32768);
                var iconPath = new StringBuilder(32768);
                int iconIndex;
                link.GetPath(target, target.Capacity, IntPtr.Zero, 0);
                link.GetArguments(arguments, arguments.Capacity);
                link.GetWorkingDirectory(directory, directory.Capacity);
                link.GetDescription(description, description.Capacity);
                link.GetIconLocation(iconPath, iconPath.Capacity, out iconIndex);
                return new Shortcut
                {
                    TargetPath = target.ToString(),
                    Arguments = arguments.ToString(),
                    WorkingDirectory = directory.ToString(),
                    Description = description.ToString(),
                    IconPath = iconPath.ToString(),
                    IconIndex = iconIndex
                };
            }
            finally { Marshal.FinalReleaseComObject(instance); }
        }

        public static void Write(string path, string target, string arguments, string directory, string description)
        {
            Write(path, target, arguments, directory, description, null, 0);
        }

        public static void Write(string path, string target, string arguments, string directory, string description,
            string iconPath, int iconIndex)
        {
            object instance = Activator.CreateInstance(Type.GetTypeFromCLSID(ShellLinkClass, true));
            try
            {
                var link = (IShellLinkW)instance;
                link.SetPath(target);
                link.SetArguments(arguments);
                link.SetWorkingDirectory(directory);
                link.SetDescription(description);
                if (!String.IsNullOrEmpty(iconPath)) link.SetIconLocation(iconPath, iconIndex);
                ((IPersistFile)instance).Save(path, true);
            }
            finally { Marshal.FinalReleaseComObject(instance); }
        }

        [ComImport]
        [Guid("000214F9-0000-0000-C000-000000000046")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellLinkW
        {
            // Keep the native vtable order, including methods this helper does not call.
            void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int length, IntPtr findData, uint flags);
            void GetIDList(out IntPtr itemIdList);
            void SetIDList(IntPtr itemIdList);
            void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder description, int length);
            void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string description);
            void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder directory, int length);
            void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
            void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder arguments, int length);
            void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
            void GetHotkey(out short hotkey);
            void SetHotkey(short hotkey);
            void GetShowCmd(out int command);
            void SetShowCmd(int command);
            void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int length, out int index);
            void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int index);
            void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
            void Resolve(IntPtr window, uint flags);
            void SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
        }
    }
}
