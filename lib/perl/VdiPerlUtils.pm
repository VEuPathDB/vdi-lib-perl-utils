package VdiPerlUtils;

use strict;
use Exporter;
use File::Copy;
use File::Basename;
use DBI;
use DBI qw(:sql_types);
use JSON qw( );
use DbiBatchExecutor;
use Data::Dumper;

our @ISA = 'Exporter';
our @EXPORT = qw(validationError getRefGenome getRefGenomeGeneIds getMetadata writeUdIdsToTempTable getDbh getOrgAbbrev $VALIDATION_ERROR_CODE writeInferredOrganisms);

our $VALIDATION_ERROR_CODE = 99;

sub getDbh {
  my $connectString = "DBI:Pg:dbname=$ENV{DB_NAME};host=$ENV{DB_HOST};port=$ENV{DB_PORT}";

  my $dbh = DBI->connect($connectString, $ENV{DB_USER}, $ENV{DB_PASS}) || die "Couldn't connect to database: " . DBI->errstr;

  $dbh->{RaiseError} = 1;
  return $dbh;
}

sub getMetadata {
  my ($metaJsonFile) = @_;

  my $json_text = do {
    open(my $json_fh, "<:encoding(UTF-8)", $metaJsonFile)
      or die("Can't open \"$metaJsonFile\": $!\n");
    local $/;
    <$json_fh>
  };

  my $json = JSON->new;
  return $json->decode($json_text);
}

# return the orgNameForFiles of the genome declared as a dependency
sub getRefGenome {
  my ($metaJsonFile) = @_;

  my $metadata = getMetadata($metaJsonFile);
  my $dependencies = $metadata->{dependencies};

  validationError("Must be exactly one reference genome, not " . scalar(@{ $dependencies || [] }))
      unless ($dependencies && @$dependencies == 1);

  my $genomeIdentifier = $dependencies->[0]->{resourceIdentifier};

  # extract org name from eg PlasmoDB-51_Pfalciparum3D7_Genome
  $genomeIdentifier =~ /^[A-Za-z]+-\d+_(.+)_Genome/ || validationError("Invalid genome resource format: $genomeIdentifier");
  my $orgNameForFiles = $1;
  return $orgNameForFiles;
}

sub  getRefGenomeGeneIds {
  my ($dbh, $orgNameForFiles) = @_;

  my $orgAbbrev = getOrgAbbrev($dbh, $orgNameForFiles);

  my $sql = "select source_id from webready.geneattributes_p where org_abbrev = ?";

  print STDERR "execute query to find gene ids for $orgNameForFiles\n";
  my $sh = $dbh->prepare($sql);
  $sh->execute($orgAbbrev);

  my $geneIds = {};
  while (my ($sourceId) = $sh->fetchrow_array()) {
    $geneIds->{$sourceId} = 1;
  }
  $sh->finish();
  
  return $geneIds;
}

sub getOrgAbbrev {
  my ($dbh, $orgNameForFiles) = @_;

  my $sql = "select internal_abbrev from apidbtuning.organismattributes where name_for_filenames = ?";

  print STDERR "execute query to get org_abbrev\n";
  my $sh = $dbh->prepare($sql);
  $sh->execute($orgNameForFiles);
  my ($orgAbbrev) = $sh->fetchrow_array();
  validationError("Can't find organism $orgNameForFiles") unless $orgAbbrev;
  return $orgAbbrev;
}

sub validationError {
  my ($msg) = @_;

  print STDOUT "$msg\n";
  exit($VALIDATION_ERROR_CODE);
}


sub writeUdIdsToTempTable {
  my ($dbh, $allUdIds, $tblName, $idColName, $distinctFlag) = @_;

  my $start = time;
  my $autocommit = $dbh->{AutoCommit};
  $dbh->{AutoCommit} = 0; # required for batch executor

  print STDERR "Writing IDs to temp table $tblName\n";
  # use postgres's TEMP TABLE feature so no cleanup will be needed
  $dbh->do("CREATE TEMP TABLE $tblName ($idColName TEXT)");
  $dbh->do("CREATE index ${tblName}_id_ix on $tblName ($idColName)");
  $dbh->do("CREATE index ${tblName}_lc_id_ix on $tblName (lower($idColName))");
  my $tmpSth = $dbh->prepare("INSERT INTO $tblName VALUES (?)");
  my $tmpBatchExecutor = new DbiBatchExecutor(100, 1000);
  my @tmpIdArray;

  my %seen;
  foreach my $udId (@$allUdIds) {
    next if $distinctFlag && $seen{lc($udId)};
    $seen{lc($udId)} = 1;
    push(@tmpIdArray, $udId);
    $tmpBatchExecutor->periodicallyExecuteBatch($dbh, $tmpSth, 0, [SQL_VARCHAR], \@tmpIdArray);
  }
  $tmpBatchExecutor->periodicallyExecuteBatch($dbh, $tmpSth, 1, [SQL_VARCHAR], \@tmpIdArray);

  $dbh->do("ANALYZE $tblName");

  $dbh->{AutoCommit} = $autocommit;
  my $dur = time - $start;
  print STDERR "Done writing to $tblName ($dur seconds)\n";
}

sub writeInferredOrganisms {
  my ($dbh, $schema, $userDatasetId, $inferredOrgAbbrevs) = @_;

  print STDERR "Writing to $schema.ud_IdInferredOrganisms\n";
  my $sth = $dbh->prepare("INSERT INTO $schema.ud_IdInferredOrganisms (user_dataset_id, org_abbrev) VALUES (?, ?)");
  $sth->execute($userDatasetId, $_) for @$inferredOrgAbbrevs;
}

1;
