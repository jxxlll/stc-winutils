// Keep this in sync with the embedded fallback in html/stcwinutils.ps1.
// The served copy is built by tools/build-stcappitem.sh.
public class StcAppItem : System.ComponentModel.INotifyPropertyChanged
{
    private bool _selected;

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

    public event System.ComponentModel.PropertyChangedEventHandler PropertyChanged;
}
