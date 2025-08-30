//+------------------------------------------------------------------+
//|                                                GotobiEA (MT5)    |
//|  Buy-only EA for Japanese Gotobi days                            |
//+------------------------------------------------------------------+
#property copyright ""
#property version   "1.1"
#property strict

#include <Trade/Trade.mqh>
CTrade trade;

// Inputs
input string SymbolToTrade      = "USDJPY";   // trading symbol (base)
input double Lots               = 0.10;       // lots
input int    SL_Pips            = 25;         // stop loss (pips)
input int    TP_Pips            = 25;         // take profit (pips)
input int    MaxSpreadPips      = 2;          // max spread (pips)
// Server-time schedule (Exness)
input bool   UseServerSchedule  = true;       // use server time only
input string EntryTimeServer    = "15:00";    // entry time (server)
input string ExitTimeServer     = "00:55";    // exit time (server)
// JST schedule (legacy)
input string EntryTimeJST       = "00:00";    // entry time JST (legacy)
input string ExitTimeJST        = "09:55";    // exit time JST (legacy)
input bool   OneTradePerDay     = true;       // one trade per day
input int    Magic              = 90530;      // magic number
input int    MaxDeviationPoints = 20;         // max deviation (points)
input bool   UseServerTime      = true;       // convert JST to server time for entry/exit (legacy)
input bool   VerboseTimingLog   = false;      // log timing map for debugging/backtest
input int    EntryWindowMinutes = 1;          // entry window minutes
input bool   EntryAtServerMidnight = false;   // if true, force entry at 00:00 server time

// Internal state
string g_symbol;
string g_gv_last_trade_key;
int    g_entry_seconds = -1;     // JST
int    g_exit_seconds  = -1;     // JST
int    g_entry_window_minutes = 10; // entry window (minutes) -> set from input on init
int    g_entry_server_seconds = -1;
int    g_exit_server_seconds  = -1;
int    g_entry_srv_seconds     = -1; // server schedule
int    g_exit_srv_seconds      = -1; // server schedule

bool ParseHHMM(const string hhmm, int &out_seconds)
{
   int pos = StringFind(hhmm, ":");
   if(pos < 0) return false;
   string hs = StringSubstr(hhmm, 0, pos);
   string ms = StringSubstr(hhmm, pos+1);
   int h = (int)StringToInteger(hs);
   int m = (int)StringToInteger(ms);
   if(h < 0 || h > 23 || m < 0 || m > 59) return false;
   out_seconds = h*3600 + m*60;
   return true;
}

MqlDateTime JSTNowStruct()
{
   // JST = GMT + 9h
   datetime t = TimeGMT() + 9*60*60;
   MqlDateTime dt; TimeToStruct(t, dt);
   return dt;
}

int JSTYmd()
{
   MqlDateTime dt = JSTNowStruct();
   return dt.year*10000 + dt.mon*100 + dt.day;
}

bool IsWeekdayJST()
{
   MqlDateTime dt = JSTNowStruct();
   // 0=Sun ... 6=Sat
   return (dt.day_of_week >= 1 && dt.day_of_week <= 5);
}

bool IsGotobiDayJST()
{
   MqlDateTime dt = JSTNowStruct();
   int d = dt.day;
   return (d==5 || d==10 || d==15 || d==20 || d==25 || d==30);
}

int JSTSecondsSinceMidnight()
{
   MqlDateTime dt = JSTNowStruct();
   return dt.hour*3600 + dt.min*60 + dt.sec;
}

// Server time helpers
MqlDateTime ServerNowStruct()
{
   datetime t = TimeTradeServer();
   MqlDateTime dt; TimeToStruct(t, dt);
   return dt;
}

int ServerSecondsSinceMidnight()
{
   MqlDateTime dt = ServerNowStruct();
   return dt.hour*3600 + dt.min*60 + dt.sec;
}

bool IsWeekdayServerDOW(int dow)
{
   return (dow>=1 && dow<=5);
}

bool IsGotobiDayServerYmd(int ymd)
{
   int d = ymd % 100; // YYYYMMDD -> DD
   return (d==5 || d==10 || d==15 || d==20 || d==25 || d==30);
}

int NormalizeSecOfDay(int s)
{
   while(s < 0) s += 86400;
   while(s >= 86400) s -= 86400;
   return s;
}

int JSTtoServerSecondsOfDay(int jst_seconds)
{
   // server_offset = server - GMT
   int server_offset = (int)(TimeTradeServer() - TimeGMT());
   int server_seconds = jst_seconds - 9*3600 + server_offset;
   return NormalizeSecOfDay(server_seconds);
}

datetime ServerToJST(datetime tserver)
{
   int server_offset = (int)(TimeTradeServer() - TimeGMT());
   return tserver - server_offset + 9*3600;
}

double PipToPointsCoeff(const string sym)
{
   int digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   // 5-digit or 3-digit -> 10 points per pip
   return (digits==5 || digits==3) ? 10.0 : 1.0;
}

bool HasOpenPosition(const string sym)
{
   // Check any open position for this symbol and our magic (hedging/netting safe)
   int total = PositionsTotal();
   for(int i=0;i<total;i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      string psym = (string)PositionGetString(POSITION_SYMBOL);
      if(psym!=sym) continue;
      long pmagic = (long)PositionGetInteger(POSITION_MAGIC);
      if(pmagic!=Magic) continue;
      long type = (long)PositionGetInteger(POSITION_TYPE);
      if(type==POSITION_TYPE_BUY || type==POSITION_TYPE_SELL)
         return true;
   }
   return false;
}

bool SpreadOk(const string sym, int max_spread_pips)
{
   int spread_points = (int)SymbolInfoInteger(sym, SYMBOL_SPREAD);
   double pip_points = PipToPointsCoeff(sym);
   double spread_pips = spread_points / pip_points;
   return (spread_pips <= (double)max_spread_pips);
}

double NormalizeLots(const string sym, double lots)
{
   double minv = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double maxv = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   if(lots < minv) lots = minv;
   if(lots > maxv) lots = maxv;
   double steps = MathFloor(lots/step + 0.5);
   return steps*step;
}

string LastTradeGVKey(const string sym)
{
   return "GotobiEA_LastTrade_" + sym;
}

string LastTradeSrvGVKey(const string sym)
{
   return "GotobiEA_LastTradeSrv_" + sym;
}

string OpenExitSrvGVKey(const string sym)
{
   return "GotobiEA_OpenExitSrv_" + sym;
}

bool DidTradeTodayGV(const string key, int today_ymd)
{
   if(!GlobalVariableCheck(key)) return false;
   double v = GlobalVariableGet(key);
   return ((int)v == today_ymd);
}

void MarkTradedTodayGV(const string key, int today_ymd)
{
   GlobalVariableSet(key, (double)today_ymd);
}

// Try to resolve broker-specific symbol suffix/prefix (e.g., USDJPYm)
string ResolveSymbol(const string base)
{
   if(SymbolSelect(base, true)) return base;
   int total = (int)SymbolsTotal(false); // all symbols
   for(int i=0;i<total;i++)
   {
      string s = SymbolName(i, false);
      if(StringFind(s, base)==0) // starts with base
      {
         if(SymbolSelect(s, true)) return s;
      }
   }
   return _Symbol;
}

void CloseAtExitIfNeeded()
{
   if(UseServerSchedule)
   {
      if(g_exit_srv_seconds < 0) return;
      MqlDateTime nowdt = ServerNowStruct();
      int nowsec = ServerSecondsSinceMidnight();
      int now_ymd = nowdt.year*10000 + nowdt.mon*100 + nowdt.day;

      bool exit_after_entry = (g_exit_srv_seconds > g_entry_srv_seconds);

      int total = PositionsTotal();
      for(int i=total-1;i>=0;i--)
      {
         ulong pticket = PositionGetTicket(i);
         if(pticket==0) continue;
         if(!PositionSelectByTicket(pticket)) continue;
         string psym = (string)PositionGetString(POSITION_SYMBOL);
         if(psym!=g_symbol) continue;
         long pmagic = (long)PositionGetInteger(POSITION_MAGIC);
         if(pmagic!=Magic) continue;

         datetime open_srv = (datetime)PositionGetInteger(POSITION_TIME);
         MqlDateTime odt; TimeToStruct(open_srv, odt);
         int open_ymd = odt.year*10000 + odt.mon*100 + odt.day;

         // Determine target exit day (server)
         int target_exit_ymd = open_ymd;
         if(!exit_after_entry)
         {
            MqlDateTime tmp = odt; tmp.day += 1; datetime t = StructToTime(tmp); TimeToStruct(t, tmp);
            target_exit_ymd = tmp.year*10000 + tmp.mon*100 + tmp.day;
         }

         bool should_close = false;
         // Primary: scheduled exit time/day
         if(now_ymd > target_exit_ymd) should_close = true;
         else if(now_ymd == target_exit_ymd && nowsec >= g_exit_srv_seconds) should_close = true;
         // Failsafe: if position still exists when next entry time arrives on a later day, close it
         if(!should_close && now_ymd > open_ymd && nowsec >= g_entry_srv_seconds)
            should_close = true;

         if(!should_close) continue;

         trade.SetExpertMagicNumber(Magic);
         trade.SetDeviationInPoints(MaxDeviationPoints);
         bool ok = trade.PositionClose(pticket);
         if(ok)
            Print("Closed position at server exit for ", g_symbol, " ticket=", pticket);
         else
            PrintFormat("Close failed ticket=%I64u err=%d", pticket, GetLastError());
      }
   }
   else
   {
      // Legacy JST exit
      int now_jst_sec = JSTSecondsSinceMidnight();
      if(g_exit_seconds < 0) return;
      if(now_jst_sec < g_exit_seconds) return;

      int total = PositionsTotal();
      for(int i=total-1;i>=0;i--)
      {
         ulong pticket = PositionGetTicket(i);
         if(pticket==0) continue;
         if(!PositionSelectByTicket(pticket)) continue;
         string psym = (string)PositionGetString(POSITION_SYMBOL);
         if(psym!=g_symbol) continue;
         long pmagic = (long)PositionGetInteger(POSITION_MAGIC);
         if(pmagic!=Magic) continue;

         trade.SetExpertMagicNumber(Magic);
         trade.SetDeviationInPoints(MaxDeviationPoints);
         bool ok = trade.PositionClose(pticket);
         if(ok)
            Print("Closed position at JST exit for ", g_symbol, " ticket=", pticket);
         else
            PrintFormat("Close failed ticket=%I64u err=%d", pticket, GetLastError());
      }
   }
}

int OnInit()
{
   string base = (StringLen(SymbolToTrade) > 0) ? SymbolToTrade : _Symbol;
   g_symbol = ResolveSymbol(base);
   g_gv_last_trade_key = LastTradeGVKey(g_symbol);
   // Ensure symbol is visible in MarketWatch
   SymbolSelect(g_symbol, true);

   // Parse schedules
   if(UseServerSchedule)
   {
      if(!ParseHHMM(EntryTimeServer, g_entry_srv_seconds))
      {
         Print("Invalid EntryTimeServer: ", EntryTimeServer);
         return(INIT_PARAMETERS_INCORRECT);
      }
      if(!ParseHHMM(ExitTimeServer, g_exit_srv_seconds))
      {
         Print("Invalid ExitTimeServer: ", ExitTimeServer);
         return(INIT_PARAMETERS_INCORRECT);
      }
   }
   else
   {
      if(!ParseHHMM(EntryTimeJST, g_entry_seconds))
      {
         Print("Invalid EntryTimeJST: ", EntryTimeJST);
         return(INIT_PARAMETERS_INCORRECT);
      }
      if(!ParseHHMM(ExitTimeJST, g_exit_seconds))
      {
         Print("Invalid ExitTimeJST: ", ExitTimeJST);
         return(INIT_PARAMETERS_INCORRECT);
      }
      if(g_exit_seconds <= g_entry_seconds)
         Print("Note: ExitTimeJST is not after EntryTimeJST. Ensure intent.");
   }

   // Configure trade parameters dynamically for broker compatibility
   int fill_mode = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
   if(fill_mode==SYMBOL_FILLING_FOK)
      trade.SetTypeFilling(ORDER_FILLING_FOK);
   else if(fill_mode==SYMBOL_FILLING_IOC)
      trade.SetTypeFilling(ORDER_FILLING_IOC);
   else
      trade.SetTypeFilling(ORDER_FILLING_RETURN);
   trade.SetExpertMagicNumber(Magic);
   trade.SetDeviationInPoints(MaxDeviationPoints);

   // Precompute server-mapped entry/exit seconds (legacy JST mapping)
   if(!UseServerSchedule)
   {
      g_entry_server_seconds = JSTtoServerSecondsOfDay(g_entry_seconds);
      g_exit_server_seconds  = JSTtoServerSecondsOfDay(g_exit_seconds);
   }

   // Set entry window from input
   g_entry_window_minutes = EntryWindowMinutes;

   if(VerboseTimingLog)
   {
      MqlDateTime s = ServerNowStruct();
      if(UseServerSchedule)
      {
         PrintFormat("[Timing] Server now %04d-%02d-%02d %02d:%02d:%02d, EntrySrv=%s ExitSrv=%s",
                     s.year,s.mon,s.day,s.hour,s.min,s.sec, EntryTimeServer, ExitTimeServer);
      }
      else
      {
         MqlDateTime j = JSTNowStruct();
         PrintFormat("[Timing] JST now %04d-%02d-%02d %02d:%02d:%02d, Server now %04d-%02d-%02d %02d:%02d:%02d",
                     j.year,j.mon,j.day,j.hour,j.min,j.sec,
                     s.year,s.mon,s.day,s.hour,s.min,s.sec);
         PrintFormat("[Timing] EntryJST %s -> Server %02d:%02d, ExitJST %s -> Server %02d:%02d",
                     EntryTimeJST, g_entry_server_seconds/3600, (g_entry_server_seconds%3600)/60,
                     ExitTimeJST,  g_exit_server_seconds/3600,  (g_exit_server_seconds%3600)/60);
      }
   }

   return(INIT_SUCCEEDED);
}

void OnTick()
{
   // time-based exit first
   CloseAtExitIfNeeded();

   // Determine gotobi using server calendar (Exness)
   MqlDateTime sdt = ServerNowStruct();
   int today_ymd = sdt.year*10000 + sdt.mon*100 + sdt.day;
   int nowsec = ServerSecondsSinceMidnight();

   // Build exit day for this schedule (exit may be next day if exit<entry)
   
   // Build exit day for this schedule (exit may be next day if exit<entry)
   bool exit_after_entry = true;
   if(UseServerSchedule)
      exit_after_entry = (g_exit_srv_seconds > g_entry_srv_seconds);
   else
      exit_after_entry = (g_exit_server_seconds > g_entry_server_seconds);

   // Compute exit day ymd candidate for entry taken today
   int exit_day_ymd_for_entry = today_ymd;
   if(!exit_after_entry)
   {
      // exit is next server day relative to entry
      MqlDateTime tmp = sdt; tmp.day += 1; datetime t = StructToTime(tmp); TimeToStruct(t, tmp);
      exit_day_ymd_for_entry = tmp.year*10000 + tmp.mon*100 + tmp.day;
   }

   // One trade per exit day (server)
   string srvKey = LastTradeSrvGVKey(g_symbol);
   if(OneTradePerDay && DidTradeTodayGV(srvKey, exit_day_ymd_for_entry))
      return;

   int entrysec = UseServerSchedule ? g_entry_srv_seconds : (UseServerTime ? g_entry_server_seconds : g_entry_seconds);
   if(nowsec < entrysec) return;
   if(nowsec > entrysec + g_entry_window_minutes*60) return;

   if(HasOpenPosition(g_symbol)) return;
   if(!SpreadOk(g_symbol, MaxSpreadPips)) return;

   // Check server weekday and gotobi for EXIT day (Tokyo fix day)
   MqlDateTime exitdt; exitdt.year = exit_day_ymd_for_entry/10000; exitdt.mon = (exit_day_ymd_for_entry/100)%100; exitdt.day = exit_day_ymd_for_entry%100; exitdt.hour=0; exitdt.min=0; exitdt.sec=0;
   datetime exit_time = StructToTime(exitdt);
   MqlDateTime exs; TimeToStruct(exit_time, exs);
   if(!IsWeekdayServerDOW(exs.day_of_week) || !IsGotobiDayServerYmd(exit_day_ymd_for_entry)) return;

   MqlTick tick;
   if(!SymbolInfoTick(g_symbol, tick)) return;

   double pip_points = PipToPointsCoeff(g_symbol);
   double point      = SymbolInfoDouble(g_symbol, SYMBOL_POINT);

   double price = tick.ask;
   double sl = 0.0, tp = 0.0; // No SL/TP per request

   int stops_level_points = (int)SymbolInfoInteger(g_symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double min_dist = stops_level_points * point;
   if(sl > 0 && (price - sl) < min_dist) sl = 0.0;
   if(tp > 0 && (tp - price) < min_dist) tp = 0.0;

   double lots = NormalizeLots(g_symbol, Lots);

   trade.SetExpertMagicNumber(Magic);
   // Market execution (price=0.0) avoids invalid price/fill issues
   bool ok = trade.Buy(lots, g_symbol, 0.0, sl, tp, "GotobiEA");
   if(ok)
   {
      PrintFormat("Gotobi buy sent: %s lots=%.2f SL=%.3f TP=%.3f",
                  g_symbol, lots, sl, tp);
      if(OneTradePerDay)
         MarkTradedTodayGV(srvKey, exit_day_ymd_for_entry);
      // Remember which exit day this position is for
      GlobalVariableSet(OpenExitSrvGVKey(g_symbol), (double)exit_day_ymd_for_entry);
   }
   else
   {
      int err = GetLastError();
      PrintFormat("Order failed (%d)", err);
   }
}
