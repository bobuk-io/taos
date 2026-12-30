TaoWindows.TaoLocalSeal.Process = new TaoWindows.TaoLocalSeal(System.Security.Cryptography.RandomNumberGenerator.GetBytes(32));
await TaoStoreScopeTests.RunAsync();
await TaoWindows.TaoBlobFilesTests.RunAsync();
TaoWindows.TaoFileTransferTests.RunDecisions();
await TaoHistorySearchTests.RunAsync();
