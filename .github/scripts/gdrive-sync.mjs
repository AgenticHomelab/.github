import fs from 'node:fs';
import { google } from 'googleapis';

function requireEnv(name) {
  const value = process.env[name];
  if (!value || !value.trim()) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value.trim();
}

function sanitizeSegment(value) {
  return value.replace(/[^a-zA-Z0-9._-]/g, '-');
}

function escapeDriveQueryValue(value) {
  return value.replace(/\\/g, '\\\\').replace(/'/g, "\\'");
}

async function findExistingFiles(drive, folderId, fileName) {
  const q = [
    `name = '${escapeDriveQueryValue(fileName)}'`,
    `'${escapeDriveQueryValue(folderId)}' in parents`,
    'trashed = false',
  ].join(' and ');

  const response = await drive.files.list({
    q,
    fields: 'files(id, name)',
    pageSize: 10,
    supportsAllDrives: true,
    includeItemsFromAllDrives: true,
  });

  return response.data.files ?? [];
}

async function main() {
  const saJson = requireEnv('GDRIVE_SA_JSON');
  const folderId = requireEnv('GDRIVE_FOLDER_ID');
  const repoName = requireEnv('REPO_NAME');
  const branchName = requireEnv('BRANCH_NAME');
  const action = requireEnv('ACTION');
  const inputFile = (process.env.INPUT_FILE || 'repo-context.md').trim();

  if (action !== 'upsert' && action !== 'delete') {
    throw new Error(`Unsupported ACTION: ${action} (expected "upsert" or "delete")`);
  }

  let credentials;
  try {
    credentials = JSON.parse(saJson);
  } catch {
    throw new Error('GDRIVE_SA_JSON is not valid JSON');
  }

  const auth =
    credentials?.type === 'authorized_user'
      ? google.auth.fromJSON(credentials)
      : new google.auth.GoogleAuth({
          credentials,
          scopes: ['https://www.googleapis.com/auth/drive'],
        });
  const drive = google.drive({ version: 'v3', auth });

  const fileName = `${sanitizeSegment(repoName)}--${sanitizeSegment(branchName)}.md`;
  const existingFiles = await findExistingFiles(drive, folderId, fileName);

  if (action === 'upsert') {
    if (!fs.existsSync(inputFile)) {
      throw new Error(`Input file does not exist: ${inputFile}`);
    }

    if (existingFiles.length > 0) {
      const targetId = existingFiles[0].id;
      await drive.files.update({
        fileId: targetId,
        media: {
          mimeType: 'text/markdown',
          body: fs.createReadStream(inputFile),
        },
        fields: 'id, name',
        supportsAllDrives: true,
      });
      console.log(`Updated Google Drive file: ${fileName} (id: ${targetId})`);
    } else {
      const created = await drive.files.create({
        requestBody: {
          name: fileName,
          parents: [folderId],
          mimeType: 'text/markdown',
        },
        media: {
          mimeType: 'text/markdown',
          body: fs.createReadStream(inputFile),
        },
        fields: 'id, name',
        supportsAllDrives: true,
      });
      console.log(`Created Google Drive file: ${fileName} (id: ${created.data.id})`);
    }
    return;
  }

  if (existingFiles.length === 0) {
    console.log(`Google Drive file already absent: ${fileName}`);
    return;
  }

  for (const file of existingFiles) {
    await drive.files.delete({
      fileId: file.id,
      supportsAllDrives: true,
    });
    console.log(`Deleted Google Drive file: ${fileName} (id: ${file.id})`);
  }
}

main().catch((error) => {
  // Log only high-level error metadata; never dump full error objects, headers, or credentials.
  const status = error?.code ?? error?.response?.status;
  const message = error instanceof Error ? error.message : 'Unknown error';
  console.error(
    status ? `gdrive-sync failed (status ${status}): ${message}` : `gdrive-sync failed: ${message}`,
  );
  process.exit(1);
});
