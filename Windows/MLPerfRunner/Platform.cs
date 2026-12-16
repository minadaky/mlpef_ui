global using System;
global using System.Collections.Generic;
global using System.IO;
global using System.Linq;
global using System.Threading;
global using System.Threading.Tasks;
using System.Runtime.InteropServices;
using System.Text;
using System.Web.Script.Serialization;

namespace System.Runtime.CompilerServices
{
    internal static class IsExternalInit { }
}

namespace MLPerfRunner
{
    public static class Platform
    {
        public static string NativeArchitecture
        {
            get
            {
                if (!IsWow64Process2(GetCurrentProcess(), out _, out ushort machine))
                    throw new System.ComponentModel.Win32Exception();
                return machine switch
                {
                    0x8664 => "x64", 0xaa64 => "arm64",
                    _ => throw new PlatformNotSupportedException("The official Windows client requires x64 or ARM64 Windows.")
                };
            }
        }

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool IsWow64Process2(IntPtr process, out ushort processMachine, out ushort nativeMachine);

        internal static string RelativePath(string directory, string child) =>
            child.Substring(directory.Length + 1).Replace('\\', '/');

        internal static string Quote(string argument)
        {
            var value = new StringBuilder("\"");
            int slashes = 0;
            foreach (char character in argument)
            {
                if (character == '\\') { slashes++; continue; }
                value.Append('\\', character == '"' ? slashes * 2 + 1 : slashes);
                value.Append(character);
                slashes = 0;
            }
            return value.Append('\\', slashes * 2).Append('"').ToString();
        }
    }

    public static class Json
    {
        private static JavaScriptSerializer Serializer() => new() { MaxJsonLength = 16 * 1024 * 1024 };

        public static string Write(object data) => Serializer().Serialize(data);

        public static Dictionary<string, object> Read(string text)
        {
            try { return Object(Serializer().DeserializeObject(text)); }
            catch (Exception ex) when (ex is ArgumentException or InvalidOperationException)
            {
                throw new InvalidDataException("Invalid JSON: " + ex.Message, ex);
            }
        }

        internal static Dictionary<string, object> Object(object value) =>
            value as Dictionary<string, object> ?? throw new InvalidDataException("Expected a JSON object.");

        internal static string Text(this Dictionary<string, object> value, string key) =>
            value.TryGetValue(key, out var item) && item is string text ? text :
            throw new InvalidDataException($"Missing or invalid JSON string: {key}.");

        internal static string? OptionalText(this Dictionary<string, object> value, string key) =>
            value.TryGetValue(key, out var item) ? item as string : null;

        internal static string[] TextArray(this Dictionary<string, object> value, string key) =>
            value.Required<object[]>(key).Select(item => item as string
                ?? throw new InvalidDataException($"Expected only strings in JSON field: {key}.")).ToArray();

        internal static T Required<T>(this Dictionary<string, object> value, string key) =>
            value.TryGetValue(key, out var item) && item is T typed ? typed :
            throw new InvalidDataException($"Missing or invalid JSON field: {key}.");
    }
}
