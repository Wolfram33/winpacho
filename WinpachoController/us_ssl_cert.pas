unit us_ssl_cert;

{#############################################################################
 HTTPS certificates of the controller.

 A local certificate authority ("winpacho Local CA") is created once and
 trusted once in the Windows store of the current user. It signs the server
 certificate, which covers localhost plus every vhost domain. Rebuilding the
 server certificate for a new vhost therefore needs neither a new trust step
 nor a browser restart: browsers already trust the CA that signed it.

 Installations before 2.5.0 used a self-signed server certificate that had to
 be trusted again after every new vhost. Such a certificate is replaced by a
 CA-signed one on the next start, and the user is asked once to trust the CA.
#############################################################################}

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Dialogs, Controls, Process,
  default_config_vars,
  us_common_functions,
  us_common_procedures;

procedure us_auto_generate_ssl_cert;                     // Start: issue the server certificate when missing or outdated
function  us_regenerate_cert_for_all_vhosts: boolean;    // Reissue the server cert for localhost + all vhost domains
function  us_local_ca_trusted: boolean;                  // Local CA is in the Windows user Root store
procedure us_trust_ssl_cert;                             // Add the local CA to the Windows user certificate store
procedure us_offer_trust_ssl_cert_once;                  // Interactive start: offer to trust the local CA (asked once)
procedure us_offer_vhost_cert_trust(const intro:string); // After adding vhosts: ask only while the CA is untrusted
function  us_export_local_ca(const list_file:string; out ca_file:string): boolean;  // Vhost export: save the CA next to the list
function  us_adopt_exported_ca(const list_file:string; out note:string): boolean;   // Vhost import: take over the CA saved next to the list

implementation

const
  CA_CERT_NAME     = 'winpacho-ca.crt';
  CA_KEY_NAME      = 'winpacho-ca.key';
  CERT_CONF_NAME   = 'winpacho-cert.cnf';
  CA_SUBJECT       = '/O=winpacho/CN=winpacho Local CA';
  SERVER_SUBJECT   = '/O=winpacho/CN=localhost';
  CA_DAYS          = '3650';    // 10 years
  // 825 days is the longest server certificate validity macOS and iOS accept,
  // even from a private CA. An expired certificate is reissued at the next start.
  SERVER_DAYS      = '825';
  CA_RENEW_SECONDS = '2592000'; // Renew the CA when it expires within 30 days
  LOCALHOST_SAN    = 'DNS:localhost,IP:127.0.0.1,IP:::1';
  // New key: installations before 2.5.0 already answered the old
  // TrustCertPromptDone question for their self-signed certificate.
  TRUST_PROMPT_KEY = 'LocalCaTrustPromptDone';
  // The CA travels with the Vhost list (winpacho-vhosts.txt -> winpacho-vhosts.ca.pem):
  // certificate and private key in one PEM file
  CA_EXPORT_EXT    = '.ca.pem';
  CA_IMPORT_CERT   = 'ca-import.crt';
  CA_IMPORT_KEY    = 'ca-import.key';
  MAX_CA_PEM_LINES = 400;       // Certificate plus key are about 70 lines: more is another file
  PEM_CERT_BEGIN   = '-----BEGIN CERTIFICATE-----';
  PEM_CERT_END     = '-----END CERTIFICATE-----';
  PEM_KEY_BEGIN    = '-----BEGIN PRIVATE KEY-----';
  PEM_KEY_END      = '-----END PRIVATE KEY-----';

{ Full path of a file in the Apache server_certs folder }
function cert_path(const file_name:string): string;
begin
  Result := US_APACHE_CERTS + '\' + file_name;
end;

{ Run a program hidden in the server_certs folder and wait for it.
  Returns its exit code, -1 when it could not be started. Its output
  (stdout and stderr) is returned in output for error messages. }
function run_hidden(const exe:string; const args:array of string; out output:string): integer;
var
  exit_code :integer;
begin
  Result := -1;
  output := '';
  try
    If RunCommandInDir(US_APACHE_CERTS, exe, args, output, exit_code,
                       [poUsePipes, poNoConsole, poStderrToOutPut], swoHIDE) = 0 Then
      Result := exit_code;
  except
    on E: Exception do output := E.Message;
  end;
end;

{ Run the bundled openssl.exe; True when it succeeded }
function run_openssl(const args:array of string; out output:string): boolean;
begin
  Result := run_hidden(US_APACHE_BIN + '\openssl.exe', args, output) = 0;
end;

{ Tell the user why a certificate step failed, with openssl's own words }
procedure show_cert_error(const what, details:string);
begin
  us_MessageDlg('Apache SSL',
    what + sLineBreak + sLineBreak +
    'OpenSSL reported:' + sLineBreak + Copy(details, 1, 600),
    mtError,[mbOk],0);
end;

{ OpenSSL configuration for both certificates. Written for every run so the
  server section carries the current subjectAltName list. Deliberately
  independent of the bundled openssl.cnf, whose defaults (SHA-1, no CA
  extensions) do not fit a certificate authority. }
function write_cert_config(const san_ext:string): boolean;
var
  sList :TStringList;
begin
  Result := False;
  sList  := TStringList.Create;
  try
    sList.Add('[req]');
    sList.Add('distinguished_name = req_dn');
    sList.Add('[req_dn]');
    sList.Add('[v3_local_ca]');
    sList.Add('basicConstraints = critical,CA:TRUE,pathlen:0');
    sList.Add('keyUsage = critical,keyCertSign,cRLSign');
    sList.Add('subjectKeyIdentifier = hash');
    sList.Add('[v3_server]');
    sList.Add('basicConstraints = critical,CA:FALSE');
    sList.Add('keyUsage = critical,digitalSignature,keyEncipherment');
    sList.Add('extendedKeyUsage = serverAuth');
    sList.Add('subjectKeyIdentifier = hash');
    sList.Add('authorityKeyIdentifier = keyid,issuer');
    sList.Add('subjectAltName = ' + san_ext);
    try
      sList.SaveToFile(cert_path(CERT_CONF_NAME));
      Result := True;
    except
      on E: Exception do
        show_cert_error('The certificate settings could not be written to' + sLineBreak +
                        US_APACHE_CERTS + '.', E.Message);
    end;
  finally
    sList.Free;
  end;
end;

{ The local CA exists and stays valid for at least 30 more days }
function local_ca_usable: boolean;
var
  output :string;
begin
  Result := FileExists(cert_path(CA_CERT_NAME)) and FileExists(cert_path(CA_KEY_NAME)) and
            run_openssl(['x509', '-in', CA_CERT_NAME, '-noout', '-checkend', CA_RENEW_SECONDS], output);
end;

{ Create the local CA. Needs the config file written by write_cert_config. }
function create_local_ca: boolean;
var
  output :string;
begin
  Result := run_openssl(['req', '-x509', '-config', CERT_CONF_NAME, '-extensions', 'v3_local_ca',
                         '-newkey', 'rsa:3072', '-noenc', '-sha256',
                         '-keyout', CA_KEY_NAME, '-out', CA_CERT_NAME,
                         '-days', CA_DAYS, '-subj', CA_SUBJECT], output);
  If Not Result Then
    show_cert_error('The winpacho certificate authority could not be created.', output);
end;

{ Replace dest_name by src_name inside the server_certs folder }
function replace_cert_file(const src_name, dest_name:string): boolean;
begin
  Result := False;
  If FileExists(cert_path(dest_name)) and Not SysUtils.DeleteFile(cert_path(dest_name)) Then Exit;
  Result := RenameFile(cert_path(src_name), cert_path(dest_name));
end;

{ Remove the intermediate files of a certificate run }
procedure delete_cert_temp_files;
begin
  SysUtils.DeleteFile(cert_path('server.csr'));
  SysUtils.DeleteFile(cert_path('server.key.new'));
  SysUtils.DeleteFile(cert_path('server.crt.new'));
  SysUtils.DeleteFile(cert_path(CERT_CONF_NAME));
end;

{ Issue a new server key and certificate signed by the local CA (created
  first when missing or about to expire). Key and certificate are written
  under temporary names first, so a failed run keeps the working pair. }
function issue_server_cert(const san_ext:string): boolean;
var
  output :string;
begin
  Result := False;
  If Not FileExists(US_APACHE_BIN + '\openssl.exe') Then Exit;  // OpenSSL not available
  ForceDirectories(US_APACHE_CERTS);
  try
    If Not write_cert_config(san_ext) Then Exit;
    If (Not local_ca_usable) and (Not create_local_ca) Then Exit;

    If Not run_openssl(['req', '-new', '-config', CERT_CONF_NAME, '-newkey', 'rsa:2048', '-noenc',
                        '-sha256', '-keyout', 'server.key.new', '-out', 'server.csr',
                        '-subj', SERVER_SUBJECT], output)
       or Not run_openssl(['x509', '-req', '-in', 'server.csr', '-CA', CA_CERT_NAME,
                           '-CAkey', CA_KEY_NAME, '-days', SERVER_DAYS, '-sha256',
                           '-extfile', CERT_CONF_NAME, '-extensions', 'v3_server',
                           '-out', 'server.crt.new'], output) Then
     begin
       show_cert_error('The server certificate could not be issued.', output);
       Exit;
     end;

    Result := replace_cert_file('server.crt.new', 'server.crt') and
              replace_cert_file('server.key.new', 'server.key');
    If Not Result Then
      show_cert_error('The new server certificate could not replace the old one in' + sLineBreak +
                      US_APACHE_CERTS + '.', 'Close any program that has server.crt or server.key open.');
  finally
    delete_cert_temp_files;
  end;

  If Result Then us_enable_apache_ssl;  // Certificate ready: https works out of the box
end;

{ The server certificate is (re)issued when it is missing, no longer valid
  under a usable local CA (expired, or signed by an earlier CA) or one of
  winpacho's own self-signed certificates from before 2.5.0. A certificate
  from another issuer, e.g. made with the certificate generator form, is
  left alone. }
function server_cert_needs_issue: boolean;
var
  output :string;
begin
  If Not FileExists(USF_CERT) Then Exit(True);
  If local_ca_usable and run_openssl(['verify', '-CAfile', CA_CERT_NAME, 'server.crt'], output) Then
    Exit(False);
  run_openssl(['x509', '-in', 'server.crt', '-noout', '-issuer'], output);
  Result := Pos('O=winpacho', output) > 0;
end;

procedure us_auto_generate_ssl_cert;
begin
  If server_cert_needs_issue Then
    us_regenerate_cert_for_all_vhosts;
end;

{ subjectAltName list: localhost plus every ServerName in httpd-vhosts.conf,
  each domain with a matching *.domain wildcard }
function vhost_san_list: string;
var
  sList, seen :TStringList;
  line, dom   :string;
  i, sp       :integer;
begin
  Result := LOCALHOST_SAN;
  If Not FileExists(USF_APACHE_VHOST_CNF) Then Exit;
  sList := TStringList.Create;
  seen  := TStringList.Create;
  try
    try
      sList.LoadFromFile(USF_APACHE_VHOST_CNF);
    except
      on E: Exception do
       begin
         show_cert_error('The Vhost configuration could not be read, so the certificate' + sLineBreak +
                         'covers localhost only.', E.Message);
         Exit;
       end;
    end;
    seen.Add('localhost');
    for i:=0 to sList.Count-1 do
     begin
       line := Trim(sList[i]);
       If LowerCase(Copy(line,1,11)) <> 'servername ' Then Continue;
       dom := Trim(Copy(line, 12, Length(line)));
       sp  := Pos(' ', dom);                       // Keep only the first token
       If sp > 0 Then dom := Copy(dom, 1, sp-1);
       If us_is_valid_hostname(dom) and (seen.IndexOf(dom) < 0) Then
        begin
          seen.Add(dom);
          Result := Result + ',DNS:' + dom + ',DNS:*.' + dom;
        end;
     end;
  finally
    seen.Free;
    sList.Free;
  end;
end;

function us_regenerate_cert_for_all_vhosts: boolean;
begin
  Result := issue_server_cert(vhost_san_list);
end;

{ SHA-1 thumbprint of a certificate in server_certs as Windows shows it
  (hex, no colons) }
function cert_thumbprint(const cert_name:string): string;
var
  output :string;
  p      :integer;
begin
  Result := '';
  If Not run_openssl(['x509', '-in', cert_name, '-noout', '-fingerprint', '-sha1'], output) Then Exit;
  p := Pos('=', output);                           // "sha1 Fingerprint=8D:B9:..."
  If p = 0 Then Exit;
  Result := StringReplace(Trim(Copy(output, p+1, Length(output))), ':', '', [rfReplaceAll]);
end;

{ A certificate in server_certs is in the Windows user Root store }
function cert_trusted(const cert_name:string): boolean;
var
  thumb, output :string;
begin
  Result := False;
  If Not FileExists(cert_path(cert_name)) Then Exit;
  thumb := cert_thumbprint(cert_name);
  If thumb = '' Then Exit;
  Result := run_hidden('certutil', ['-user', '-store', 'Root', thumb], output) = 0;
end;

function us_local_ca_trusted: boolean;
begin
  Result := cert_trusted(CA_CERT_NAME);
end;

{ Add the local CA to the certificate store of the current user (no admin
  needed). Windows shows its own confirmation prompt before importing. }
procedure us_trust_ssl_cert;
var
  output :string;
begin
  If Not local_ca_usable Then us_regenerate_cert_for_all_vhosts;  // Creates the CA and a server certificate it signed
  If Not FileExists(cert_path(CA_CERT_NAME)) Then
   begin
     us_MessageDlg('Trust Certificate',
       'The winpacho certificate authority does not exist and could not be' + sLineBreak +
       'created. Check that core\apache2\bin\openssl.exe is present.', mtWarning,[mbOk],0);
     Exit;
   end;

  If run_hidden('certutil', ['-user', '-addstore', 'Root', cert_path(CA_CERT_NAME)], output) = 0 Then
    us_MessageDlg('Trust Certificate',
      'The winpacho certificate authority is now trusted for the' + sLineBreak +
      'current Windows user.' + sLineBreak + sLineBreak +
      'Restart your browser completely once (Firefox reads the Windows' + sLineBreak +
      'certificates only when it starts) and restart Apache.' + sLineBreak + sLineBreak +
      'https://localhost and every Vhost - also Vhosts you create' + sLineBreak +
      'later - are then shown as secure without asking again.', mtInformation,[mbOk],0)
  Else
    us_MessageDlg('Trust Certificate',
      'Could not add the certificate authority to the Windows store.' + sLineBreak +
      'The Windows security prompt may have been declined.', mtWarning,[mbOk],0);
end;

procedure us_offer_trust_ssl_cert_once;
begin
  If us_ini_get(USF_US_CONF_INI,'APP',TRUST_PROMPT_KEY) = 'true' Then Exit; // Already asked
  If Not FileExists(cert_path(CA_CERT_NAME)) Then Exit;                    // Nothing to trust yet
  If us_local_ca_trusted Then Exit;                                        // Nothing to do

  //--Remember the question was asked, whatever the answer is
  us_ini_set(USF_US_CONF_INI,'APP',TRUST_PROMPT_KEY,'true');

  If us_MessageDlg('Trust HTTPS certificates?',
    'HTTPS is ready: winpacho signs the certificate for https://localhost' + sLineBreak +
    'and all Vhosts with its own local certificate authority.' + sLineBreak + sLineBreak +
    'Trust this certificate authority once, and browsers show every' + sLineBreak +
    'winpacho https page as secure - also Vhosts you create later.' + sLineBreak +
    'Windows asks for a final confirmation; afterwards restart your' + sLineBreak +
    'browser completely and restart Apache.' + sLineBreak + sLineBreak +
    'Moving from an older winpacho with an exported Vhost list? Answer No' + sLineBreak +
    'and import it (Apache > Apache Vhosts > Import Vhosts): the certificate' + sLineBreak +
    'authority you trusted there comes along, nothing to trust again.' + sLineBreak + sLineBreak +
    'You can also do this any time later via menu:' + sLineBreak +
    'Apache > Apache SSL > Trust certificate in Windows',
    mtConfirmation,[mbYes,mbNo],0) = mrYes Then
      us_trust_ssl_cert;
end;

procedure us_offer_vhost_cert_trust(const intro:string);
begin
  If us_local_ca_trusted Then Exit;  // Rebuilt certificate is signed by the trusted CA: nothing to do
  If us_MessageDlg('Vhosts created - trust certificates?',
    intro + sLineBreak + sLineBreak +
    'HTTPS is set up for the new domains. Browsers drop their warning' + sLineBreak +
    'once the winpacho certificate authority is trusted - a single step,' + sLineBreak +
    'not needed again for later Vhosts.' + sLineBreak + sLineBreak +
    'Trust it in Windows now?' + sLineBreak +
    '(Also available later: Apache > Apache SSL > Trust certificate in Windows.)',
    mtConfirmation,[mbYes,mbNo],0) = mrYes Then
      us_trust_ssl_cert;
end;

{ Lines from begin_mark to end_mark (inclusive) of a PEM file; empty when
  the block is missing or not closed }
procedure pem_block(source:TStringList; const begin_mark, end_mark:string; block:TStringList);
var
  i      :integer;
  inside :boolean;
begin
  block.Clear;
  inside := False;
  for i:=0 to source.Count-1 do
   begin
     If Trim(source[i]) = begin_mark Then inside := True;
     If inside Then block.Add(Trim(source[i]));
     If inside and (Trim(source[i]) = end_mark) Then Exit;
   end;
  block.Clear;  // Never closed
end;

{ Vhost export: the local CA (certificate and private key) is saved next to
  the Vhost list, so the next installation can go on signing with the CA the
  browsers trust already. False when there is no usable CA or the file could
  not be written - the list itself is complete without it. }
function us_export_local_ca(const list_file:string; out ca_file:string): boolean;
var
  pem, part :TStringList;
begin
  Result  := False;
  ca_file := ChangeFileExt(list_file, CA_EXPORT_EXT);
  If Not local_ca_usable Then Exit;
  pem  := TStringList.Create;
  part := TStringList.Create;
  try
    try
      pem.LoadFromFile(cert_path(CA_CERT_NAME));
      part.LoadFromFile(cert_path(CA_KEY_NAME));
      pem.AddStrings(part);
      pem.SaveToFile(ca_file);
      Result := True;
    except
      on E: Exception do
        show_cert_error('The certificate authority could not be saved to' + sLineBreak + ca_file + '.', E.Message);
    end;
  finally
    part.Free;
    pem.Free;
  end;
end;

{ The CA in ca-import.crt/.key may replace the local one: it is a winpacho CA
  valid for 30 more days, its key belongs to it, and Windows trusts it
  already. Only then does taking it over save the trust step - and it never
  makes Windows trust anything new. '' when usable, otherwise the reason. }
function imported_ca_problem: string;
var
  output, cert_pubkey, key_pubkey :string;
begin
  If Not run_openssl(['x509', '-in', CA_IMPORT_CERT, '-noout', '-subject', '-ext', 'basicConstraints'], output)
     or (Pos('winpacho Local CA', output) = 0) or (Pos('CA:TRUE', output) = 0) Then
    Exit('it is not a winpacho certificate authority');
  If Not run_openssl(['x509', '-in', CA_IMPORT_CERT, '-noout', '-checkend', CA_RENEW_SECONDS], output) Then
    Exit('it has expired or expires within 30 days');
  If Not run_openssl(['x509', '-in', CA_IMPORT_CERT, '-noout', '-pubkey'], cert_pubkey)
     or Not run_openssl(['pkey', '-in', CA_IMPORT_KEY, '-pubout'], key_pubkey)
     or (Trim(cert_pubkey) <> Trim(key_pubkey)) Then
    Exit('its private key does not belong to its certificate');
  If Not cert_trusted(CA_IMPORT_CERT) Then
    Exit('Windows does not trust it for this user (another PC or Windows account)');
  Result := '';
end;

{ Vhost import: when the file saved by us_export_local_ca lies next to the
  list and holds a CA this Windows user trusts already, it replaces the local
  CA. The caller reissues the server certificate afterwards. True when the CA
  was taken over; note tells the user what happened ('' = no such file, or
  it is the CA in use anyway). }
function us_adopt_exported_ca(const list_file:string; out note:string): boolean;
var
  pem, cert, key :TStringList;
  ca_file, problem :string;
begin
  Result  := False;
  note    := '';
  ca_file := ChangeFileExt(list_file, CA_EXPORT_EXT);
  If Not FileExists(ca_file) or Not FileExists(US_APACHE_BIN + '\openssl.exe') Then Exit;

  pem  := TStringList.Create;
  cert := TStringList.Create;
  key  := TStringList.Create;
  try
    try
      ForceDirectories(US_APACHE_CERTS);
      pem.LoadFromFile(ca_file);
      If pem.Count <= MAX_CA_PEM_LINES Then
       begin
         pem_block(pem, PEM_CERT_BEGIN, PEM_CERT_END, cert);
         pem_block(pem, PEM_KEY_BEGIN, PEM_KEY_END, key);
       end;
      If (cert.Count = 0) or (key.Count = 0) Then
        problem := 'it does not hold a certificate and its private key'
      Else
       begin
         cert.SaveToFile(cert_path(CA_IMPORT_CERT));
         key.SaveToFile(cert_path(CA_IMPORT_KEY));
         problem := imported_ca_problem;
       end;

      If problem <> '' Then
        note := 'The certificate authority in ' + ExtractFileName(ca_file) + ' was not taken over:' + sLineBreak +
                problem + '. This installation keeps its own.'
      Else If FileExists(cert_path(CA_CERT_NAME))
              and (cert_thumbprint(CA_IMPORT_CERT) = cert_thumbprint(CA_CERT_NAME)) Then
        note := ''   // Same CA: nothing to do
      Else If replace_cert_file(CA_IMPORT_CERT, CA_CERT_NAME) and replace_cert_file(CA_IMPORT_KEY, CA_KEY_NAME) Then
       begin
         Result := True;
         note   := 'The certificate authority of the old installation was taken over' + sLineBreak +
                   '(' + ExtractFileName(ca_file) + '): Windows and the browsers trust it already.';
       end
      Else
       begin
         // Certificate and key no longer belong together: without the
         // certificate the next certificate run creates a fresh CA
         SysUtils.DeleteFile(cert_path(CA_CERT_NAME));
         note := 'The certificate authority in ' + ExtractFileName(ca_file) + ' could not replace the' + sLineBreak +
                 'files in ' + US_APACHE_CERTS + '. A new one was created.';
       end;
    except
      on E: Exception do
        note := 'The certificate authority in ' + ExtractFileName(ca_file) + ' could not be read' + sLineBreak +
                '(' + E.Message + '). This installation keeps its own.';
    end;
  finally
    SysUtils.DeleteFile(cert_path(CA_IMPORT_CERT));
    SysUtils.DeleteFile(cert_path(CA_IMPORT_KEY));
    key.Free;
    cert.Free;
    pem.Free;
  end;
end;

end.
