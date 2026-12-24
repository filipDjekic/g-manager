using System.Security.Cryptography;using System.Text.Json;using GManager.Client.Protocol;using NSec.Cryptography;
namespace GManager.Client.Service;
public sealed record StoredIdentity(Guid IdentityId,Guid StationId,long KeyVersion,byte[] PrivateKey);
public sealed class ProtectedIdentityStore(ClientEnvironment environment) {
 readonly string directory=environment.StateDirectory;
 string IdentityPath=>Path.Combine(directory,"identity.dpapi");
 public string SnapshotPath=>Path.Combine(directory,"snapshot.dpapi");
 string LegacySnapshotPath=>Path.Combine(directory,"snapshot.json");
 public string PolicySnapshotPath=>Path.Combine(directory,"station-policy.json");
 DataProtectionScope Scope=>environment.Development?DataProtectionScope.CurrentUser:DataProtectionScope.LocalMachine;
 static readonly byte[] RecoveryEntropy="GManager.Client.Recovery.v1"u8.ToArray();
 public StoredIdentity? Load(){if(!File.Exists(IdentityPath))return null;var bytes=ProtectedData.Unprotect(File.ReadAllBytes(IdentityPath),null,Scope);try{return JsonSerializer.Deserialize<StoredIdentity>(bytes);}finally{CryptographicOperations.ZeroMemory(bytes);}}
 public void Save(StoredIdentity value){Directory.CreateDirectory(directory);var clear=JsonSerializer.SerializeToUtf8Bytes(value);try{var encrypted=ProtectedData.Protect(clear,null,Scope);AtomicWrite(IdentityPath,encrypted);}finally{CryptographicOperations.ZeroMemory(clear);}}
 public void SaveSnapshot(object value)
 {
  byte[] clear=JsonSerializer.SerializeToUtf8Bytes(value);
  try
  {
   var protectedState=ProtectedData.Protect(clear,RecoveryEntropy,DataProtectionScope.CurrentUser);
   AtomicWrite(SnapshotPath,JsonSerializer.SerializeToUtf8Bytes(new { Version=1, ProtectedState=protectedState }));
  }
  finally { CryptographicOperations.ZeroMemory(clear); }
 }
 public T? LoadSnapshot<T>() where T:class => LoadSnapshot<T>(out _);
 internal T? LoadSnapshot<T>(out bool legacy) where T:class
 {
  legacy=false;
  FileStream file;
  try { file=File.Open(SnapshotPath,FileMode.Open,FileAccess.Read,FileShare.Read | FileShare.Delete); }
  catch(FileNotFoundException)
  {
   try { file=File.Open(LegacySnapshotPath,FileMode.Open,FileAccess.Read,FileShare.Read | FileShare.Delete); }
   catch(FileNotFoundException) { return default; }
   legacy=true;
  }
  using(file)
  {
   if(file.Length>1024*1024) throw new InvalidDataException("Recovery snapshot is too large");
   using var document=JsonDocument.Parse(file);
   var root=document.RootElement;
   if(legacy)
   {
    // Upgrade the previous ACL-protected record through the cold-start reconciliation path.
    return root.Deserialize<T>() ?? throw new InvalidDataException("Legacy recovery snapshot is empty");
   }
   if(!root.GetProperty("Version").TryGetInt32(out int schema) || schema!=1) throw new InvalidDataException("Unknown recovery snapshot format");
   var clear=ProtectedData.Unprotect(root.GetProperty("ProtectedState").GetBytesFromBase64(),RecoveryEntropy,DataProtectionScope.CurrentUser);
   try { return JsonSerializer.Deserialize<T>(clear) ?? throw new InvalidDataException("Recovery snapshot is empty"); }
   finally { CryptographicOperations.ZeroMemory(clear); }
  }
 }
 public void SavePolicy<T>(T value){Directory.CreateDirectory(directory);AtomicWrite(PolicySnapshotPath,JsonSerializer.SerializeToUtf8Bytes(value));}
 public T? LoadPolicy<T>() where T:class
 {
  if(!File.Exists(PolicySnapshotPath)) return null;
  return JsonSerializer.Deserialize<T>(File.ReadAllBytes(PolicySnapshotPath))
   ?? throw new InvalidDataException("Cached station policy is empty");
 }
 public static void AtomicWrite(string path,byte[] bytes){var temp=path+".tmp";using(var file=new FileStream(temp,FileMode.Create,FileAccess.Write,FileShare.None,4096,FileOptions.WriteThrough)){file.Write(bytes);file.Flush(true);}for(int attempt=0;;attempt++){try{File.Move(temp,path,true);break;}catch(IOException)when(attempt<9){Thread.Sleep(25);}}}
}
public sealed class Ed25519Signer: IChallengeSigner,IDisposable {static readonly SignatureAlgorithm Algorithm=SignatureAlgorithm.Ed25519;readonly Key key;public Ed25519Signer(byte[]? raw=null){key=raw is null?Key.Create(Algorithm,new KeyCreationParameters{ExportPolicy=KeyExportPolicies.AllowPlaintextExport}):Key.Import(Algorithm,raw,KeyBlobFormat.RawPrivateKey,new KeyCreationParameters{ExportPolicy=KeyExportPolicies.AllowPlaintextExport});}public byte[] Export()=>key.Export(KeyBlobFormat.RawPrivateKey);public string PublicKeyBase64=>Convert.ToBase64String(key.PublicKey.Export(KeyBlobFormat.PkixPublicKey));public string Sign(string value)=>Convert.ToBase64String(Algorithm.Sign(key,System.Text.Encoding.UTF8.GetBytes(value))).TrimEnd('=').Replace('+','-').Replace('/','_');public void Dispose()=>key.Dispose();}
