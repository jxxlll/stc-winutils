// Keep this in sync with the embedded fallback in html/stcwinutils.ps1.
// The served copy is built by tools/build-stcappitem.sh.
public class StcAppItem : System.ComponentModel.INotifyPropertyChanged
{
    private bool _selected;
    private bool _installed;
    private string _installedVersion = "";
    private string _runState = "";
    private string _runKind = "";

    public string Key { get; set; }
    public string Name { get; set; }
    public string Category { get; set; }
    public string Description { get; set; }
    public string Homepage { get; set; }
    public string WingetId { get; set; }
    public string File { get; set; }
    public string Type { get; set; }
    public string Url { get; set; }
    public string Args { get; set; }
    public bool Cache { get; set; }
    public bool Wait { get; set; }
    public string SearchBlob { get; set; }

    public bool Selected
    {
        get { return _selected; }
        set
        {
            if (_selected == value) { return; }
            _selected = value;
            var handler = PropertyChanged;
            if (handler != null) { handler(this, new System.ComponentModel.PropertyChangedEventArgs("Selected")); }
        }
    }

    public string SourceLabel
    {
        get
        {
            if (Cache) { return "LOCAL"; }
            if (!string.IsNullOrEmpty(WingetId)) { return "WINGET"; }
            return "LINK";
        }
    }

    public string StatusLabel
    {
        get
        {
            if (Cache) { return "cached"; }
            if (!string.IsNullOrEmpty(WingetId)) { return "on demand"; }
            return "web";
        }
    }

    public string Subtitle
    {
        get
        {
            if (!string.IsNullOrEmpty(WingetId)) { return Category + " | " + WingetId; }
            if (!string.IsNullOrEmpty(Type)) { return Category + " | " + Type; }
            return Category;
        }
    }

    // Live install state.  The worker never touches this class: it writes
    // plain values into a synchronized map and the UI thread copies them in.
    public bool Installed
    {
        get { return _installed; }
        set
        {
            if (_installed == value) { return; }
            _installed = value;
            Raise("Installed");
            Raise("StateLabel");
            Raise("StateKind");
        }
    }

    public string InstalledVersion
    {
        get { return _installedVersion; }
        set
        {
            string next = value ?? "";
            if (_installedVersion == next) { return; }
            _installedVersion = next;
            Raise("InstalledVersion");
            Raise("StateLabel");
        }
    }

    public string RunState { get { return _runState; } }
    public string RunKind { get { return _runKind; } }

    public void SetRunState(string state, string kind)
    {
        string nextState = state ?? "";
        string nextKind = kind ?? "";
        if (_runState == nextState && _runKind == nextKind) { return; }
        _runState = nextState;
        _runKind = nextKind;
        Raise("RunState");
        Raise("RunKind");
        Raise("StateLabel");
        Raise("StateKind");
    }

    public string StateLabel
    {
        get
        {
            if (!string.IsNullOrEmpty(_runState)) { return _runState; }
            if (_installed)
            {
                if (!string.IsNullOrEmpty(_installedVersion)) { return "Installed " + _installedVersion; }
                return "Installed";
            }
            return "";
        }
    }

    public string StateKind
    {
        get
        {
            if (!string.IsNullOrEmpty(_runKind)) { return _runKind; }
            if (_installed) { return "installed"; }
            return "idle";
        }
    }

    private void Raise(string name)
    {
        var handler = PropertyChanged;
        if (handler != null) { handler(this, new System.ComponentModel.PropertyChangedEventArgs(name)); }
    }

    public event System.ComponentModel.PropertyChangedEventHandler PropertyChanged;
}
