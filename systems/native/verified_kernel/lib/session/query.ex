defmodule SalixVerifiedKernel.Session.Query do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    ArchiveMatch,
    Command,
    FenceStamp,
    Fork,
    HandoverHost,
    History,
    Lifecycle,
    LoopHost,
    Presentation,
    RepairHost,
    Request,
    Restart,
    ScheduledPresentation,
    Settlement,
    WriteValidation
  }

  alias SalixVerifiedKernel.Session.Query.{
    Compaction,
    Provenance,
    Repair,
    Reply,
    Round,
    Runtime,
    State,
    Storage
  }

  def query_table do
    State.table() ++
      Reply.table() ++
      Round.table() ++
      Compaction.table() ++
      Repair.table() ++
      Runtime.table() ++
      Storage.table() ++
      Provenance.table() ++
      Fork.query_table() ++
      Command.table() ++
      Presentation.table() ++
      ScheduledPresentation.table() ++
      Settlement.table() ++
      Restart.table() ++
      Request.table() ++
      ArchiveMatch.table() ++
      LoopHost.table() ++
      HandoverHost.table() ++
      WriteValidation.table() ++
      FenceStamp.table() ++
      RepairHost.table() ++
      History.record_admission_table()
  end

  def lifecycle_table do
    Lifecycle.table() ++ Fork.lifecycle_table()
  end
end
