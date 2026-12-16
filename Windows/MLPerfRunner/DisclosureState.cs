namespace MLPerfRunner;

internal sealed record DisclosureState(bool HistoryExpanded = false, bool AdvancedExpanded = false)
{
    public static DisclosureState Load(string path)
    {
        if (!File.Exists(path)) return new();
        var data = Json.Read(File.ReadAllText(path));
        return new(data.Required<bool>("HistoryExpanded"), data.Required<bool>("AdvancedExpanded"));
    }

    public void Save(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        string temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temporary, Json.Write(this));
            if (File.Exists(path)) File.Replace(temporary, path, null);
            else File.Move(temporary, path);
        }
        finally
        {
            if (File.Exists(temporary)) File.Delete(temporary);
        }
    }
}
