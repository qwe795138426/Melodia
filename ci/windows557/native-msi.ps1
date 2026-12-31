# Test harness only. Avoid COM default-member binding in PowerShell 7.
if (-not ('Msi557Native' -as [type])) {
Add-Type @'
using System;
using System.Collections.Generic;
using System.Text;
using System.Runtime.InteropServices;
public static class Msi557Native {
    private const uint Ok=0, MoreData=234, NoMoreItems=259, UnknownProduct=1605, AllContexts=7;
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern uint MsiEnumProductsExW(string product,string sid,uint context,uint index,StringBuilder found,out uint foundContext,IntPtr foundSid,IntPtr sidLength);
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern uint MsiGetProductInfoExW(string product,string sid,uint context,string property,StringBuilder value,ref uint length);
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    internal static extern uint MsiOpenDatabaseW(string path,IntPtr mode,out uint db);
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    internal static extern uint MsiDatabaseOpenViewW(uint db,string sql,out uint view);
    [DllImport("msi.dll", ExactSpelling=true)]
    internal static extern uint MsiViewExecute(uint view,uint record);
    [DllImport("msi.dll", ExactSpelling=true)]
    internal static extern uint MsiViewFetch(uint view,out uint record);
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    private static extern uint MsiRecordGetStringW(uint record,uint field,StringBuilder value,ref uint length);
    [DllImport("msi.dll", ExactSpelling=true)]
    internal static extern uint MsiViewClose(uint view);
    [DllImport("msi.dll", ExactSpelling=true)]
    internal static extern uint MsiCloseHandle(uint handle);
    [DllImport("msi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    internal static extern uint MsiDatabaseExportW(uint db,string table,string folder,string file);
    [DllImport("msi.dll", ExactSpelling=true)]
    internal static extern uint MsiDatabaseCommit(uint db);
    internal static void Check(uint rc,string stage) {
        if (rc!=Ok) throw new InvalidOperationException(stage+" returned "+rc);
    }
    private static string CanonicalCode(string code) {
        Guid guid;
        if (!Guid.TryParseExact(code,"B",out guid) || guid==Guid.Empty)
            throw new ArgumentException("Explicit nonempty braced MSI product GUID required");
        return guid.ToString("B").ToUpperInvariant();
    }
    private static bool IsContext(uint ctx) { return ctx==1 || ctx==2 || ctx==4; }
    public sealed class Product {
        public string Code { get; private set; }
        public uint Context { get; private set; }
        internal Product(string code,uint context) { Code=code; Context=context; }
        public string InstallProperty(string property) { return ProductInfo(Code,Context,property); }
    }
    public static Product[] Products(string productCode) {
        string code=CanonicalCode(productCode);
        var result=new List<Product>();
        // Null SID: current user for user contexts; machine context has no SID.
        // Exact product GUID only. Arbitrary native failures are NOT absence.
        for(uint i=0;;++i) {
            if(i>3) throw new InvalidOperationException("Unexpected MSI context count");
            var found=new StringBuilder(39);
            uint context;
            uint rc=MsiEnumProductsExW(code,null,AllContexts,i,found,out context,IntPtr.Zero,IntPtr.Zero);
            if(rc==NoMoreItems || (rc==UnknownProduct && i==0)) break;
            Check(rc,"MsiEnumProductsExW");
            if(!String.Equals(code,CanonicalCode(found.ToString()),StringComparison.Ordinal) || !IsContext(context))
                throw new InvalidOperationException("Unexpected MSI product GUID/context");
            foreach(Product row in result)
                if(row.Context==context) throw new InvalidOperationException("Duplicate MSI product context");
            result.Add(new Product(code,context));
        }
        return result.ToArray();
    }
    private static string ProductInfo(string code,uint context,string property) {
        if(!IsContext(context)) throw new ArgumentException("Invalid MSI context");
        uint n=0;
        uint rc=MsiGetProductInfoExW(code,null,context,property,null,ref n);
        if(rc==Ok && n==0) return "";
        if(rc!=MoreData && rc!=Ok) Check(rc,"MsiGetProductInfoExW length "+property);
        if(n>65535) throw new InvalidOperationException("Excessive MSI property size");
        uint capacity=n+1;var val=new StringBuilder((int)capacity);
        Check(MsiGetProductInfoExW(code,null,context,property,val,ref capacity),"MsiGetProductInfoExW value "+property);
        return val.ToString();
    }
    internal static string ReadField(uint record,uint field) {
        uint n=0;
        // Unlike MsiGetProductInfoExW, the record API forbids a null sizing buffer.
        uint rc=MsiRecordGetStringW(record,field,new StringBuilder(1),ref n);
        if(rc==Ok && n==0) return "";
        if(rc!=MoreData && rc!=Ok) Check(rc,"MsiRecordGetStringW length");
        if(n>1048576) throw new InvalidOperationException("Excessive MSI field");
        uint capacity=n+1;var val=new StringBuilder((int)capacity);
        Check(MsiRecordGetStringW(record,field,val,ref capacity),"MsiRecordGetStringW value");
        return val.ToString();
    }
}
public sealed class Msi557Database : IDisposable {
    private uint db;
    public Msi557Database(string path,bool transact) {
        Msi557Native.Check(Msi557Native.MsiOpenDatabaseW(path,transact?new IntPtr(1):IntPtr.Zero,out db),"MsiOpenDatabaseW");
    }
    private uint View(string sql) {
        if(db==0) throw new ObjectDisposedException("Msi557Database");
        uint view;
        Msi557Native.Check(Msi557Native.MsiDatabaseOpenViewW(db,sql,out view),"MsiDatabaseOpenViewW");
        uint rc=Msi557Native.MsiViewExecute(view,0);
        if(rc!=0) { Msi557Native.MsiCloseHandle(view);Msi557Native.Check(rc,"MsiViewExecute"); }
        return view;
    }
    public string[][] Query(string sql,int fields) {
        if(fields<=0) throw new ArgumentOutOfRangeException("fields");
        uint view=View(sql);
        try {
            var rows=new List<string[]>();
            for(;;) {
                uint record;
                uint rc=Msi557Native.MsiViewFetch(view,out record);
                if(rc==259) break;
                Msi557Native.Check(rc,"MsiViewFetch");
                try {
                    var row=new string[fields];
                    for(uint field=1;field<=(uint)fields;field++) row[(int)field-1]=Msi557Native.ReadField(record,field);
                    rows.Add(row);
                } finally { Msi557Native.MsiCloseHandle(record); }
            }
            return rows.ToArray();
        } finally { Msi557Native.MsiViewClose(view);Msi557Native.MsiCloseHandle(view); }
    }
    public void Exec(string sql) { uint view=View(sql);try {} finally { Msi557Native.MsiViewClose(view);Msi557Native.MsiCloseHandle(view); } }
    public void Export(string table,string folder,string file) {
        if(db==0) throw new ObjectDisposedException("Msi557Database");
        Msi557Native.Check(Msi557Native.MsiDatabaseExportW(db,table,folder,file),"MsiDatabaseExportW "+table);
    }
    public void Commit() {
        if(db==0) throw new ObjectDisposedException("Msi557Database");
        Msi557Native.Check(Msi557Native.MsiDatabaseCommit(db),"MsiDatabaseCommit");
    }
    public void Dispose() { if(db!=0) { Msi557Native.MsiCloseHandle(db);db=0; } }
}
'@
}
